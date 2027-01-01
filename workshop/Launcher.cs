using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using SteamKit2;
using SteamKit2.Internal;

namespace PortWorkshop
{
	/// <summary>
	/// The host launcher's entry into the Workshop (0.4.76), called on the launcher's own thread by PortHooks'
	/// LauncherBridge while the game is not loaded yet (the engine waits for its scene until the player starts it).
	/// A request is a JSON object with an "op"; the answer is JSON. Nothing here touches the game: it is Session
	/// and Downloads as the game's own window uses them, so a session or a list begun in the launcher is the one the
	/// window finds later. What takes time (a download, a sign-in waiting for a code, subscriptions, installed items,
	/// and a search) is started and polled ("status", "items", "searchStatus").
	/// The launcher has no game window for Report's box: "report" takes what the downloads put in place.
	/// </summary>
	public static class Launcher
	{
		private static readonly object searchGate = new object();
		private static bool searchRunning;
		private static string searchQuery = "";
		private static int searchPage;
		private static bool searchAppend;
		private static string searchReply;
		private static string searchError;
		private static CancellationTokenSource searchCancel;
		private static int searchToken;

		public static string Call(string request)
		{
			Dictionary<string, object> req;
			try
			{
				req = PortMobile.MiniJson.Parse(request ?? "") as Dictionary<string, object> ?? new Dictionary<string, object>();
			}
			catch (Exception e)
			{
				return Fail("bad request: " + e.Message);
			}
			string op = Text(req, "op");
			try
			{
				Prepare();
				switch (op)
				{
					case "status":
						return Status();
					case "start":
						Session.Start();
						return Status();
					case "signin":
						Session.SignInWithPassword(Text(req, "account"), Text(req, "password"));
						return Status();
					case "code":
						Session.SubmitCode(Text(req, "code"));
						return Status();
					case "restart":
						Session.Restart();
						return Status();
					case "signout":
						Session.SignOut();
						return Status();
					case "playing":
						Session.SetPlaying(Bool(req, "on"));
						return Status();
					case "lang":
						PortMobile.ModInstall.SetLauncherLanguage(Bool(req, "zh"));
						return Ok();
					case "close":
						return Close();
					case "items":
						return Items();
					// The native side polls Items/Status; starting a worker here keeps one bridge call from
					// holding the launcher's serial queue while a large subscription list is read.
					case "add":
						if (!Downloads.Busy)
						{
							Downloads.AddFromText(Text(req, "text"));
						}
						return Items();
					case "subscriptions":
						if (!Downloads.Busy)
						{
							Downloads.AddSubscriptions();
						}
						return Items();
					case "installed":
						if (!Downloads.Busy)
						{
							Downloads.AddInstalled();
						}
						return Items();
					case "select":
						return Select(req, true);
					case "unselect":
						return Select(req, false);
					case "selectAll":
						return Select(req, true, true);
					case "selectNone":
						return Select(req, false, true);
					case "download":
						Downloads.DownloadSelected();
						return Items();
					case "cancelDownloads":
						Downloads.CancelDownloads();
						return Items();
					case "cancelItem":
						Downloads.CancelItem((ulong)Number(req, "id", 0));
						return Items();
					case "retry":
						Downloads.RetryItem((ulong)Number(req, "id", 0));
						return Items();
					case "search":
						return StartSearch(req);
					case "searchStatus":
						return SearchStatus();
					case "cancelSearch":
						CancelSearch();
						return SearchStatus();
					case "report":
						return Report();
					case "cloudStatus":
						return CloudSaves.Status(req);
					case "cloudPull":
						return CloudSaves.Pull(req);
					case "cloudPush":
						return CloudSaves.Push(req);
					default:
						return Fail("unknown op: " + op);
				}
			}
			catch (Exception e)
			{
				WorkshopLog.Write("launcher: " + op + " failed: " + e);
				return Fail(e.Message);
			}
		}

		// ---- what the window's constructor does with the game's own paths ----

		private static bool prepared;

		/// <summary>
		/// The window sets Downloads' folder and version from the game (GenFilePaths, VersionControl); here the game is
		/// not loaded, so they come from its files: the Mods folder beside it, the version from Version.txt.
		/// </summary>
		private static void Prepare()
		{
			if (prepared)
			{
				return;
			}
			prepared = true;
			try
			{
				if (Downloads.ModsFolder == null)
				{
					Downloads.ModsFolder = Path.Combine(AppContext.BaseDirectory, "Mods");
				}
				if (Downloads.GameVersion == null)
				{
					Downloads.GameVersion = VersionFrom(Path.Combine(AppContext.BaseDirectory, "Version.txt"));
				}
				WorkshopLog.Write("launcher: mods folder " + Downloads.ModsFolder + ", game version " + Downloads.GameVersion);
				var assembly = typeof(Launcher).Assembly;
				WorkshopLog.Write("launcher: PortWorkshop " + assembly.ManifestModule.ModuleVersionId +
					" at " + assembly.Location);
			}
			catch (Exception e)
			{
				WorkshopLog.Write("launcher: the game's mods folder or version could not be read: " + e.Message);
			}
		}

		private static Version VersionFrom(string file)
		{
			try
			{
				string first = File.ReadLines(file).FirstOrDefault() ?? "";
				string number = first.Split(' ')[0].Trim();
				if (Version.TryParse(number, out Version version))
				{
					return version;
				}
			}
			catch (Exception)
			{
			}
			return new Version(1, 7);
		}

		// ---- the sign-in ----

		/// <summary>Whether a sign-in is remembered (Session's own login file, read here without loading its state).</summary>
		private static bool Remembered()
		{
			try
			{
				string[] lines = File.ReadAllLines(Path.Combine(Session.PrivateDir, "login"));
				return lines.Length >= 2 && lines[0].Length > 0 && lines[1].Length > 0;
			}
			catch (Exception)
			{
				return false;
			}
		}

		private static int Chosen()
		{
			lock (Downloads.Items)
			{
				return Downloads.Items.Count(i => i.Selected && !i.Collection);
			}
		}

		private static string Status()
		{
			var sb = new StringBuilder("{\"ok\":true,\"state\":").Append(Q(Session.State.ToString()));
			sb.Append(",\"account\":").Append(Q(Session.Account));
			sb.Append(",\"message\":").Append(Q(Session.Message));
			sb.Append(",\"codePrompt\":").Append(Q(Session.CodePrompt));
			sb.Append(",\"qr\":").Append(Q(Session.QrUrl));
			sb.Append(",\"playing\":").Append(Session.Playing ? "true" : "false");
			sb.Append(",\"playingDeclared\":").Append(Session.PlayingDeclared ? "true" : "false");
			sb.Append(",\"remembered\":").Append(Remembered() ? "true" : "false");
			sb.Append(",\"busy\":").Append(Downloads.Busy ? "true" : "false");
			sb.Append(",\"status\":").Append(Q(Downloads.Status));
			sb.Append(",\"chosen\":").Append(Chosen().ToString(CultureInfo.InvariantCulture));
			sb.Append(",\"modsFolder\":").Append(Q(Downloads.ModsFolder));
			sb.Append(",\"gameVersion\":").Append(Q(Downloads.GameVersion?.ToString()));
			return sb.Append('}').ToString();
		}

		/// <summary>
		/// The launcher hands the scene to the game: the game's own language decides from here, and the connection goes
		/// as when the window is closed (the remembered sign-in stays; the update check and the playing lease make their own).
		/// A download still writing into Mods keeps it: the launcher does not hand over while one goes on.
		/// </summary>
		private static string Close()
		{
			PortMobile.ModInstall.LauncherClosing();
			if (!Downloads.Busy && !CloudSaves.Busy)
			{
				Session.Stop();
			}
			WorkshopLog.Write("launcher closed; a transfer goes on: download " + Downloads.Busy + ", cloud " + CloudSaves.Busy);
			return "{\"ok\":true,\"busy\":" + (Downloads.Busy || CloudSaves.Busy ? "true" : "false") + "}";
		}

		// ---- the list ----

		private static string Items()
		{
			var sb = new StringBuilder("{\"ok\":true,\"busy\":").Append(Downloads.Busy ? "true" : "false");
			sb.Append(",\"status\":").Append(Q(Downloads.Status));
			var download = Downloads.DownloadSummary();
			sb.Append(",\"download\":{\"active\":").Append(download.active ? "true" : "false");
			sb.Append(",\"progress\":").Append(download.progress.ToString("0.###", CultureInfo.InvariantCulture));
			sb.Append(",\"downloaded\":").Append(download.downloaded.ToString(CultureInfo.InvariantCulture));
			sb.Append(",\"total\":").Append(download.total.ToString(CultureInfo.InvariantCulture));
			sb.Append(",\"speed\":").Append(download.speed.ToString("0", CultureInfo.InvariantCulture));
			sb.Append(",\"eta\":").Append(download.eta.ToString("0", CultureInfo.InvariantCulture));
			sb.Append(",\"index\":").Append(download.index.ToString(CultureInfo.InvariantCulture));
			sb.Append(",\"count\":").Append(download.count.ToString(CultureInfo.InvariantCulture));
			sb.Append(",\"items\":[");
			bool first = true;
			foreach (Item item in Downloads.Snapshot())
			{
				if (!first)
				{
					sb.Append(',');
				}
				first = false;
				sb.Append("{\"id\":\"").Append(item.Id.ToString(CultureInfo.InvariantCulture)).Append('"');
				sb.Append(",\"title\":").Append(Q(item.Title));
				sb.Append(",\"size\":").Append(item.Size.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"updated\":").Append(item.Updated.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"manifest\":").Append(item.Manifest.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"state\":").Append(((int)item.State).ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"progress\":").Append(item.Progress.ToString("0.###", CultureInfo.InvariantCulture));
				sb.Append(",\"error\":").Append(Q(item.Error));
				sb.Append(",\"selected\":").Append(item.Selected ? "true" : "false");
				sb.Append(",\"collection\":").Append(item.Collection ? "true" : "false");
				sb.Append(",\"requiredBy\":\"").Append(item.RequiredBy.ToString(CultureInfo.InvariantCulture)).Append("\"}");
			}
			return sb.Append("]}").ToString();
		}

		private static string Select(Dictionary<string, object> req, bool on, bool every = false)
		{
			HashSet<string> wanted = null;
			if (!every && req.TryGetValue("ids", out object raw) && raw is List<object> list)
			{
				wanted = new HashSet<string>(list.Select(Id));
			}
			lock (Downloads.Items)
			{
				foreach (Item item in Downloads.Items)
				{
					if (item.Collection)
					{
						continue;
					}
					// "Select all" means what can be fetched now; an accidental tap must not queue copies of installed mods.
					if (wanted == null && on && item.State != ItemState.Unknown && item.State != ItemState.Outdated && item.State != ItemState.Untracked)
					{
						continue;
					}
					if (wanted == null || wanted.Contains(item.Id.ToString(CultureInfo.InvariantCulture)))
					{
						item.Selected = on;
					}
				}
			}
			return Items();
		}

		/// <summary>An id as the launcher sends it: a string, or a number (ids are below 2^53, so a double holds one).</summary>
		internal static string Id(object value)
		{
			return value is double d ? ((ulong)d).ToString(CultureInfo.InvariantCulture) : Convert.ToString(value, CultureInfo.InvariantCulture) ?? "";
		}

		// ---- searching ----

		/// <summary>
		/// One page of the Workshop's items matching the text, each with what is installed under its id (as the list shows it).
		/// </summary>
		private static string StartSearch(Dictionary<string, object> req)
		{
			CancelSearch();
			lock (searchGate)
			{
				searchQuery = Text(req, "text");
				searchPage = (int)Number(req, "page", 1);
				searchAppend = Bool(req, "append");
				searchRunning = true;
				searchReply = null;
				searchError = null;
				searchCancel = new CancellationTokenSource();
				searchToken++;
			}
			string query = searchQuery;
			int page = searchPage;
			bool append = searchAppend;
			int token = searchToken;
			CancellationTokenSource cancel = searchCancel;
			Task.Run(async () =>
			{
				try
				{
					string reply = await BuildSearchReply(query, page, append, cancel.Token);
					lock (searchGate)
					{
						if (token == searchToken)
						{
							searchReply = reply;
							searchRunning = false;
						}
					}
				}
				catch (Exception) when (cancel.IsCancellationRequested)
				{
					// CancelSearch already owns the user-facing state; a stale Steam task must not overwrite it.
				}
				catch (Exception e)
				{
					WorkshopLog.Write("launcher: search failed: " + e);
					lock (searchGate)
					{
						if (token == searchToken)
						{
							searchError = e.Message;
							searchRunning = false;
						}
					}
				}
			});
			return SearchState();
		}

		private static void CancelSearch()
		{
			lock (searchGate)
			{
				searchCancel?.Cancel();
				searchCancel = null;
				searchToken++;
				if (searchRunning)
				{
					searchRunning = false;
					searchReply = null;
					searchError = Texts.Say("已取消。", "Cancelled.");
				}
			}
		}

		private static string SearchStatus()
		{
			lock (searchGate)
			{
				if (searchRunning)
				{
					return SearchState();
				}
				if (searchError != null)
				{
					string error = searchError;
					searchError = null;
					return Fail(error);
				}
				if (searchReply != null)
				{
					string reply = searchReply;
					searchReply = null;
					return reply;
				}
			}
			return SearchState();
		}

		private static string SearchState()
		{
			lock (searchGate)
			{
				var sb = new StringBuilder("{\"ok\":true,\"searching\":").Append(searchRunning ? "true" : "false");
				sb.Append(",\"query\":").Append(Q(searchQuery));
				sb.Append(",\"page\":").Append(searchPage.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"append\":").Append(searchAppend ? "true" : "false");
				return sb.Append('}').ToString();
			}
		}

		private static async Task<string> BuildSearchReply(string text, int page, bool append, CancellationToken cancel)
		{
			Task<List<PublishedFileDetails>> search = Session.Search(text, page);
			Task finished = await Task.WhenAny(search, Task.Delay(20000, cancel));
			if (finished != search)
			{
				throw new TimeoutException(Texts.Say("Steam 没有在 20 秒内回答。", "Steam did not answer within 20 seconds."));
			}
			List<PublishedFileDetails> found = await search;
			Dictionary<ulong, Downloads.Stamp> installed = Downloads.Installed(Downloads.ModsFolder);
			var sb = new StringBuilder("{\"ok\":true,\"searching\":false,\"query\":").Append(Q(text));
			sb.Append(",\"append\":").Append(append ? "true" : "false");
			sb.Append(",\"page\":").Append(page.ToString(CultureInfo.InvariantCulture));
			sb.Append(",\"results\":[");
			bool first = true;
			foreach (PublishedFileDetails one in found.Where(d => d.result == 1 && d.file_type != 2))
			{
				if (!first)
				{
					sb.Append(',');
				}
				first = false;
				string state = "Unknown";
				if (installed.TryGetValue(one.publishedfileid, out Downloads.Stamp stamp))
				{
					state = stamp == null ? "Untracked" : Downloads.UpToDate(stamp, one.hcontent_file, one.time_updated) ? "Installed" : "Outdated";
				}
				sb.Append("{\"id\":\"").Append(one.publishedfileid.ToString(CultureInfo.InvariantCulture)).Append('"');
				sb.Append(",\"title\":").Append(Q(string.IsNullOrEmpty(one.title) ? one.publishedfileid.ToString() : one.title));
				sb.Append(",\"desc\":").Append(Q(Cut(one.short_description, 400)));
				sb.Append(",\"size\":").Append(one.file_size.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"updated\":").Append(one.time_updated.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"preview\":").Append(Q(one.preview_url ?? ""));
				sb.Append(",\"subs\":").Append(one.subscriptions.ToString(CultureInfo.InvariantCulture));
				sb.Append(",\"state\":").Append(Q(state));
				sb.Append(",\"required\":").Append(Q(one.children.Count > 0 ? string.Join(",", one.children.Select(c => c.publishedfileid.ToString(CultureInfo.InvariantCulture))) : ""));
				sb.Append('}');
			}
			return sb.Append("]}").ToString();
		}

		private static string Cut(string text, int most)
		{
			text = (text ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
			return text.Length <= most ? text : text.Substring(0, most - 1) + "…";
		}

		// ---- what the downloads did ----

		private static string Report()
		{
			var sb = new StringBuilder("{\"ok\":true,\"lines\":[");
			bool first = true;
			foreach (string line in Downloads.TakeReport())
			{
				if (!first)
				{
					sb.Append(',');
				}
				first = false;
				sb.Append(Q(line));
			}
			return sb.Append("]}").ToString();
		}

		// ---- request fields and JSON ----

		internal static string Text(Dictionary<string, object> req, string key)
		{
			if (!req.TryGetValue(key, out object value) || value == null)
			{
				return "";
			}
			return value is double d ? ((ulong)d).ToString(CultureInfo.InvariantCulture) : Convert.ToString(value, CultureInfo.InvariantCulture) ?? "";
		}

		internal static bool Bool(Dictionary<string, object> req, string key)
		{
			return req.TryGetValue(key, out object value) && value != null && (value is bool b ? b : value is double d ? d != 0 : Convert.ToString(value) == "true");
		}

		private static double Number(Dictionary<string, object> req, string key, double fallback)
		{
			return req.TryGetValue(key, out object value) && value is double d && !double.IsNaN(d) ? d : fallback;
		}

		/// <summary>
		/// A JSON string safe for UIKit's strict JSON reader. Mod titles contain emoji and occasionally broken surrogate
		/// pairs; escaping every non-ASCII character and replacing lone surrogates keeps the bridge reply parseable.
		/// </summary>
		internal static string Q(string text)
		{
			var sb = new StringBuilder("\"");
			for (int at = 0; at < (text ?? "").Length; at++)
			{
				char c = text[at];
				if (c == '"' || c == '\\')
				{
					sb.Append('\\').Append(c);
				}
				else if (c < 0x20)
				{
					sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
				}
				else if (c <= 0x7e)
				{
					sb.Append(c);
				}
				else if (char.IsHighSurrogate(c) && at + 1 < text.Length && char.IsLowSurrogate(text[at + 1]))
				{
					sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
					sb.Append("\\u").Append(((int)text[at + 1]).ToString("x4", CultureInfo.InvariantCulture));
					at++;
				}
				else
				{
					// A lone surrogate cannot go through UTF-8 as JSON; NSJSONSerialization would reject the whole reply.
					sb.Append(char.IsSurrogate(c) ? "\\uFFFD" : "\\u" + ((int)c).ToString("x4", CultureInfo.InvariantCulture));
				}
			}
			return sb.Append('"').ToString();
		}

		private static string Ok()
		{
			return "{\"ok\":true}";
		}

		private static string Fail(string message)
		{
			return "{\"ok\":false,\"error\":" + Q(message) + "}";
		}
	}
}
