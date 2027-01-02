using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Tasks;
using SteamKit2;
using SteamKit2.Internal;

namespace PortWorkshop
{
	/// <summary>
	/// Steam Cloud copies of RimWorld's saves. This is a deliberate transfer, not the automatic sync Steam's
	/// own client does: the launcher can pull PC saves down and push the phone's saves back, with backups before
	/// anything is replaced. The cloud names are RimWorld's Auto-Cloud names (the part under LocalLow), so a
	/// phone save called "Save 1.rws" is "Ludeon Studios/RimWorld by Ludeon Studios/Saves/Save 1.rws" in Steam.
	/// Steam's client-side cloud containers are AES-256: the first block is the CBC IV encrypted with AES-ECB;
	/// the rest is AES-256-CBC with PKCS7 padding.
	/// </summary>
	internal static class CloudSaves
	{
		// Steam stores RimWorld's Windows Auto-Cloud paths with the platform root token. The 0.4.94 device log
		// proved the real names begin with "%WinAppDataLocalLow%", not with the path under that root.
		private const string SavePrefix = "%WinAppDataLocalLow%Ludeon Studios/RimWorld by Ludeon Studios/Saves/";
		private const string LegacySavePrefix = "Ludeon Studios/RimWorld by Ludeon Studios/Saves/";

		// Steam supplies Accept-Encoding itself. Decode explicitly so a gzip transfer body cannot be mistaken
		// for encrypted save data.
		private static readonly HttpClient http = new HttpClient(new HttpClientHandler
		{
			AutomaticDecompression = DecompressionMethods.None,
		})
		{
			Timeout = TimeSpan.FromMinutes(20),
		};
		private static readonly object gate = new object();
		private static bool busy;
		private static string message = "";
		private static byte[] key;
		private static readonly HashSet<string> uploadContentHeaders = new(StringComparer.OrdinalIgnoreCase)
		{
			"Content-Disposition", "Content-Encoding", "Content-Language", "Content-Location",
			"Content-MD5", "Content-Range", "Content-Type", "Expires", "Last-Modified",
		};
		private static readonly HashSet<string> uploadIgnoredHeaders = new(StringComparer.OrdinalIgnoreCase)
		{
			"Connection", "Content-Length", "Expect", "Host", "Transfer-Encoding",
		};

		private sealed class CloudFile
		{
			public string Name;
			public uint Size;
			public ulong Timestamp;
			public string Sha;
		}

		private sealed class LocalFile
		{
			public string Name;
			public long Size;
			public DateTime Time;
			public string Sha;
		}

		internal static bool Busy
		{
			get
			{
				lock (gate)
				{
					return busy;
				}
			}
		}

		private static string SavesFolder
		{
			get
			{
				// The engine's AppContext.BaseDirectory is its game root, already inside the LiveContainer wrapper's
				// own Documents. RimWorld's persistent root is that Documents/AppData (setup rewrites it); Session.
				// IosHome is the outer container and is deliberately not used for saves.
				return Path.Combine(IosPersistentRoot(),
					"Ludeon Studios", "RimWorld by Ludeon Studios", "Saves");
			}
		}

		// 0.4.93 accidentally wrote cloud pulls beside the outer Port17 Documents. Move only files that are not
		// already at the engine's real path, so an upgraded phone does not need one more pull to see them.
		private static bool legacySavesChecked;

		private static string LegacyIosSavesFolder
		{
			get
			{
				return Path.Combine(Session.IosHome(), "Documents", "AppData", "LocalLow",
					"Ludeon Studios", "RimWorld by Ludeon Studios", "Saves");
			}
		}

		private static string IosPersistentRoot()
		{
			string dir = Path.GetFullPath(AppContext.BaseDirectory);
			for (int at = 0; at < 6 && !string.IsNullOrEmpty(dir); at++)
			{
				if (string.Equals(Path.GetFileName(dir), "Documents", StringComparison.OrdinalIgnoreCase))
				{
					return Path.Combine(dir, "AppData", "LocalLow");
				}
				dir = Path.GetDirectoryName(dir);
			}
			string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
			if (string.IsNullOrEmpty(home) || home == "/")
			{
				home = Environment.GetEnvironmentVariable("HOME");
			}
			return Path.Combine(string.IsNullOrEmpty(home) || home == "/" ? "." : home,
				"Documents", "AppData", "LocalLow");
		}

		private static void MoveLegacyIosSaves()
		{
			if (!OperatingSystem.IsIOS() || legacySavesChecked)
			{
				return;
			}
			legacySavesChecked = true;
			try
			{
				string old = Path.GetFullPath(LegacyIosSavesFolder);
				string folder = Path.GetFullPath(SavesFolder);
				if (!Directory.Exists(old) || string.Equals(old, folder, StringComparison.OrdinalIgnoreCase))
				{
					return;
				}
				Directory.CreateDirectory(folder);
				foreach (string file in Directory.EnumerateFiles(old, "*.rws", SearchOption.TopDirectoryOnly))
				{
					string target = Path.Combine(folder, Path.GetFileName(file));
					if (!File.Exists(target))
					{
						File.Copy(file, target);
						File.SetLastWriteTimeUtc(target, File.GetLastWriteTimeUtc(file));
						WorkshopLog.Write("cloud: moved the old-path save " + Path.GetFileName(file));
					}
				}
			}
			catch (Exception e)
			{
				WorkshopLog.Write("cloud: the old-path saves could not be moved: " + e.Message);
			}
		}

		private static string BackupFolder
		{
			get
			{
				string dir = Path.Combine(Session.PrivateDir, "cloud-backups",
					DateTime.UtcNow.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture));
				Directory.CreateDirectory(dir);
				return dir;
			}
		}

		public static string Status(Dictionary<string, object> req)
		{
			List<CloudFile> cloudFiles = null;
			string problem = null;
			if (!Busy)
			{
				try
				{
					cloudFiles = Online(EnumerateSaves);
				}
				catch (Exception e)
				{
					problem = e.Message;
				}
			}
			return BuildReply(req, cloudFiles, problem);
		}

		public static string Pull(Dictionary<string, object> req)
		{
			return Run(async () =>
			{
				Directory.CreateDirectory(SavesFolder);
				MoveLegacyIosSaves();
				List<CloudFile> all = EnumerateSaves();
				WorkshopLog.Write("cloud: pull folder " + SavesFolder + ", cloud files " + all.Count);
				List<CloudFile> wanted = Names(req, all);
				WorkshopLog.Write("cloud: pull selected " + wanted.Count + " file(s)");
				var pulled = new List<string>();
				var skipped = new List<string>();
				string backup = null;
				foreach (CloudFile file in wanted)
				{
					SetMessage(Texts.Say("正在拉取：", "Pulling: ") + BaseName(file.Name));
					string target = TargetFor(file.Name);
					Directory.CreateDirectory(Path.GetDirectoryName(target));
					if (File.Exists(target))
					{
						if (FileSha(target) == file.Sha)
						{
							skipped.Add(BaseName(file.Name));
							continue;
						}
						if (backup == null)
						{
							backup = BackupFolder;
						}
						File.Copy(target, Path.Combine(backup, Path.GetFileName(target)), true);
					}
					byte[] remote = await Download(file.Name);
					string temp = target + ".cloudpart";
					File.WriteAllBytes(temp, remote);
					File.Move(temp, target, true);
					File.SetLastWriteTimeUtc(target, FromUnix(file.Timestamp));
					pulled.Add(BaseName(file.Name));
				}
				SetMessage(Texts.Say("拉取完成。", "Pull finished."));
				WorkshopLog.Write("cloud: pulled " + pulled.Count + ", skipped " + skipped.Count +
					(backup == null ? "" : ", backup " + backup));
				return Texts.Say(
					"已从 Steam 拉取 " + pulled.Count + " 个存档" + (skipped.Count > 0 ? "，跳过 " + skipped.Count + " 个相同的存档" : "") +
					(backup != null ? "；被覆盖的本地存档在 Port17 私有目录的 cloud-backups。" : "。"),
					"Pulled " + pulled.Count + " save(s) from Steam" + (skipped.Count > 0 ? "; skipped " + skipped.Count + " identical save(s)" : "") +
					(backup != null ? ". Replaced local saves are backed up in Port17's private cloud-backups folder." : "."));
			}, req, true);
		}

		public static string Push(Dictionary<string, object> req)
		{
			bool force = Launcher.Bool(req, "force");
			return Run(async () =>
			{
				List<CloudFile> cloudFiles = EnumerateSaves();
				List<LocalFile> wanted = Names(req);
				var conflicts = new List<string>();
				var toUpload = new List<LocalFile>();
				var skipped = new List<string>();
				string backup = null;
				foreach (LocalFile local in wanted)
				{
					string remoteName = CloudName(local.Name);
					CloudFile remote = cloudFiles.FirstOrDefault(f => string.Equals(f.Name, remoteName, StringComparison.Ordinal));
					if (!force && remote != null && !string.Equals(remote.Sha, local.Sha, StringComparison.OrdinalIgnoreCase))
					{
						conflicts.Add(local.Name);
						continue;
					}
					if (remote != null && string.Equals(remote.Sha, local.Sha, StringComparison.OrdinalIgnoreCase))
					{
						skipped.Add(local.Name);
						continue;
					}
					toUpload.Add(local);
				}
				if (!force && conflicts.Count > 0)
				{
					var reply = new StringBuilder("{\"ok\":true,\"needsForce\":true,\"conflicts\":[");
					for (int at = 0; at < conflicts.Count; at++)
					{
						if (at > 0)
						{
							reply.Append(',');
						}
						reply.Append(Launcher.Q(conflicts[at]));
					}
					return reply.Append("]}").ToString();
				}

				// Download the versions being replaced before opening the batch, so a slow backup cannot
				// hold the upload batch open while Steam is waiting for blocks.
				Dictionary<string, CloudFile> remoteByName = cloudFiles.ToDictionary(f => f.Name, StringComparer.Ordinal);
				foreach (LocalFile local in toUpload)
				{
					string remoteName = CloudName(local.Name);
					if (!remoteByName.TryGetValue(remoteName, out CloudFile remote))
					{
						continue;
					}
					SetMessage(Texts.Say("正在上传：", "Uploading: ") + local.Name);
					if (backup == null)
					{
						backup = BackupFolder;
					}
					byte[] old = await Download(remote.Name);
					File.WriteAllBytes(Path.Combine(backup, Path.GetFileName(remote.Name)), old);
				}

				int uploadedCount = await Upload(toUpload);
				SetMessage(Texts.Say("上传完成。", "Push finished."));
				WorkshopLog.Write("cloud: pushed " + uploadedCount + ", skipped " + skipped.Count +
					(backup == null ? "" : ", backup " + backup));
				return Texts.Say(
					"已上传 " + uploadedCount + " 个存档" + (skipped.Count > 0 ? "，跳过 " + skipped.Count + " 个相同的存档" : "") +
					(backup != null ? "；被覆盖的云端旧版先下载到 Port17 私有目录的 cloud-backups。" : "。"),
					"Uploaded " + uploadedCount + " save(s)" + (skipped.Count > 0 ? "; skipped " + skipped.Count + " identical save(s)" : "") +
					(backup != null ? ". Replaced cloud versions were downloaded into Port17's private cloud-backups folder first." : "."));
			}, req, true);
		}

		private static async Task<int> Upload(List<LocalFile> locals)
		{
			if (locals.Count == 0)
			{
				return 0;
			}
			// A hard kill can leave a Steam-side remote operation behind. Tell Steam this is a new app launch
			// and it may replace that stale operation; then always close the one batch opened here.
			ulong batch = await BeginBatch(locals.Select(local => CloudName(local.Name)));
			bool succeeded = false;
			{
				try
				{
					int uploaded = 0;
					for (int index = 0; index < locals.Count; index++)
					{
						SetMessage(Texts.Say("正在上传：", "Uploading: ") + locals[index].Name);
						WorkshopLog.Write("cloud: upload item " + (index + 1) + "/" + locals.Count + ": " + locals[index].Name +
							" local " + locals[index].Size);
						await UploadFile(locals[index], batch);
						uploaded++;
					}
					succeeded = true;
					return uploaded;
				}
				finally
				{
					await CompleteBatch(batch, succeeded ? EResult.OK : EResult.Fail);
				}
			}
		}

		private static string Run(Func<Task<string>> work, Dictionary<string, object> req, bool includeFiles)
		{
			lock (gate)
			{
				if (busy)
				{
					throw new InvalidOperationException(Texts.Say("Steam 云存档正在传输。", "A Steam Cloud transfer is already running."));
				}
				busy = true;
				message = Texts.Say("准备中……", "Preparing...");
			}
			try
			{
				HoldOnline();
				string answer = Task.Run(work).GetAwaiter().GetResult();
				List<CloudFile> files = null;
				if (includeFiles)
				{
					try
					{
						files = EnumerateSaves();
					}
					catch (Exception e)
					{
						WorkshopLog.Write("cloud: post-transfer enumerate failed: " + e.Message);
					}
				}
				return BuildReply(req, files, null, answer);
			}
			finally
			{
				Session.EndCheck();
				lock (gate)
				{
					busy = false;
				}
			}
		}

		private static void HoldOnline()
		{
			string refusal = Session.SignInForCheck(TimeSpan.FromSeconds(45)).GetAwaiter().GetResult();
			if (refusal != null)
			{
				throw new InvalidOperationException(Texts.Say(
					"没有可用的 Steam 登录：" + refusal + "。请先到 Steam 页登录。",
					"No usable Steam sign-in: " + refusal + ". Sign in on the Steam page first."));
			}
		}

		// A status read is short; transfers hold the session for their whole Run.
		private static T Online<T>(Func<T> work)
		{
			HoldOnline();
			try
			{
				return work();
			}
			finally
			{
				Session.EndCheck();
			}
		}

		private static void SetMessage(string text)
		{
			lock (gate)
			{
				message = text;
			}
			WorkshopLog.Write("cloud: " + text);
		}

		private static string CloudName(string localName) => SavePrefix + localName;
		private static string BaseName(string cloudName) => cloudName.StartsWith(SavePrefix, StringComparison.Ordinal) ? cloudName.Substring(SavePrefix.Length) : cloudName;
		private static string TargetFor(string cloudName) => Path.Combine(SavesFolder, BaseName(cloudName));
		private static DateTime FromUnix(ulong time) => DateTimeOffset.FromUnixTimeSeconds((long)time).UtcDateTime;
		private static long Unix(DateTime time) => new DateTimeOffset(time.ToUniversalTime()).ToUnixTimeSeconds();

		private static bool SaveFile(string name)
		{
			return (name.StartsWith(SavePrefix, StringComparison.Ordinal) || name.StartsWith(LegacySavePrefix, StringComparison.Ordinal)) &&
				name.EndsWith(".rws", StringComparison.OrdinalIgnoreCase);
		}

		private static List<CloudFile> EnumerateSaves()
		{
			var files = new List<CloudFile>();
			for (uint start = 0; start < 10000;)
			{
				var request = new CCloud_EnumerateUserFiles_Request { appid = Session.App, extended_details = true, count = 100, start_index = start };
				var response = Session.CloudService.EnumerateUserFiles(request).ToTask().GetAwaiter().GetResult();
				if (response.Result != EResult.OK)
				{
					throw new Exception(Texts.Say("读取 Steam 云文件失败：", "Reading Steam Cloud files failed: ") + response.Result);
				}
				foreach (CCloud_UserFile file in response.Body.files.Where(f => SaveFile(f.filename)))
				{
					files.Add(new CloudFile { Name = file.filename, Size = file.file_size, Timestamp = file.timestamp, Sha = NormalizeSha(file.file_sha) });
				}
				WorkshopLog.Write("cloud: enumerate page " + start + ": " + response.Body.files.Count + " file(s), " +
					files.Count + " save(s), total " + response.Body.total_files);
				if (files.Count == 0 && response.Body.files.Count > 0)
				{
					WorkshopLog.Write("cloud: cloud paths " + string.Join(" | ", response.Body.files.Take(12).Select(f => f.filename)));
				}
				start += (uint)response.Body.files.Count;
				if (response.Body.files.Count == 0 || start >= response.Body.total_files)
				{
					break;
				}
			}
			return files.OrderBy(f => BaseName(f.Name), StringComparer.OrdinalIgnoreCase).ToList();
		}

		private static List<LocalFile> LocalSaves()
		{
			string folder = SavesFolder;
			Directory.CreateDirectory(folder);
			var files = new List<LocalFile>();
			foreach (string file in Directory.EnumerateFiles(folder, "*.rws", SearchOption.TopDirectoryOnly))
			{
				var info = new FileInfo(file);
				files.Add(new LocalFile { Name = info.Name, Size = info.Length, Time = info.LastWriteTimeUtc, Sha = FileSha(info.FullName) });
			}
			return files.OrderBy(f => f.Name, StringComparer.OrdinalIgnoreCase).ToList();
		}

		private static List<CloudFile> Names(Dictionary<string, object> req, List<CloudFile> cloudFiles)
		{
			if (!req.TryGetValue("names", out object raw) || raw is not List<object> list || list.Count == 0)
			{
				return cloudFiles;
			}
			var wanted = new List<CloudFile>();
			foreach (string name in list.Select(Launcher.Id).Where(n => !string.IsNullOrWhiteSpace(n)))
			{
				string remote = name.StartsWith(SavePrefix, StringComparison.Ordinal) ? name : CloudName(name);
				CloudFile file = cloudFiles.FirstOrDefault(f => string.Equals(f.Name, remote, StringComparison.Ordinal));
				if (file == null)
				{
					throw new FileNotFoundException(Texts.Say("Steam 云端没有这个存档：", "Steam Cloud does not have this save: ") + name);
				}
				wanted.Add(file);
			}
			return wanted;
		}

		private static List<LocalFile> Names(Dictionary<string, object> req)
		{
			if (!req.TryGetValue("names", out object raw) || raw is not List<object> list || list.Count == 0)
			{
				return LocalSaves();
			}
			var wanted = new List<LocalFile>();
			var known = LocalSaves().ToDictionary(f => f.Name, StringComparer.OrdinalIgnoreCase);
			foreach (string name in list.Select(Launcher.Id).Where(n => !string.IsNullOrWhiteSpace(n)))
			{
				if (!known.TryGetValue(name, out LocalFile file))
				{
					throw new FileNotFoundException(Texts.Say("本地没有这个存档：", "This save is not local: ") + name);
				}
				wanted.Add(file);
			}
			return wanted;
		}

		private static async Task<byte[]> Download(string remoteName)
		{
			var request = new CCloud_ClientFileDownload_Request { appid = Session.App, filename = remoteName };
			var response = Session.CloudService.ClientFileDownload(request).ToTask().GetAwaiter().GetResult();
			if (response.Result != EResult.OK)
			{
				throw new Exception(Texts.Say("读取云端存档失败：", "Reading the cloud save failed: ") + response.Result);
			}
			CCloud_ClientFileDownload_Response body = response.Body;
			if (body.is_explicit_delete || body.url_host.Length == 0)
			{
				throw new FileNotFoundException(Texts.Say("云端存档不可用：", "The cloud save is unavailable: ") + remoteName);
			}
			byte[] data = await Http(new HttpRequestMessage(HttpMethod.Get, Url(body.url_host, body.url_path, body.use_https)), body.request_headers);
			WorkshopLog.Write("cloud: downloaded " + BaseName(remoteName) + ": http " + data.Length +
				", stored " + body.file_size + ", raw " + body.raw_file_size +
				", encrypted " + (body.encrypted ? "yes" : "no") + ", sha " + Hex(body.sha_file));
			data = DecodeCloudBody(data, body, remoteName);
			if (body.sha_file != null && body.sha_file.Length > 0 && !Sha1(data).SequenceEqual(body.sha_file))
			{
				throw new InvalidDataException(Texts.Say("云端存档校验失败：", "The cloud save failed verification: ") + remoteName);
			}
			return data;
		}

		private static byte[] DecodeCloudBody(byte[] data, CCloud_ClientFileDownload_Response body, string remoteName)
		{
			if (body.sha_file != null && body.sha_file.Length > 0 && Sha1(data).SequenceEqual(body.sha_file))
			{
				return data;
			}
			try
			{
				byte[] decoded = body.encrypted ? Decrypt(data) : CloudContainer(data, body.raw_file_size);
				if (body.encrypted && IsZip(decoded))
				{
					decoded = CloudContainer(decoded, body.raw_file_size);
				}
				if (body.sha_file != null && body.sha_file.Length > 0 && !Sha1(decoded).SequenceEqual(body.sha_file))
				{
					throw new InvalidDataException(DecodeError(data, body, remoteName, "sha mismatch"));
				}
				return decoded;
			}
			catch (Exception e) when (e is CryptographicException || e is InvalidDataException)
			{
				WorkshopLog.Write("cloud: decode failed for " + BaseName(remoteName) + ": " + e.Message);
				throw new InvalidDataException(DecodeError(data, body, remoteName, "shape mismatch"));
			}
		}

		private static byte[] CloudContainer(byte[] data, uint rawFileSize)
		{
			if (rawFileSize == 0 || data.Length == rawFileSize || !IsZip(data))
			{
				return data;
			}
			using (var input = new MemoryStream(data))
			using (var archive = new ZipArchive(input, ZipArchiveMode.Read))
			{
				ZipArchiveEntry entry = archive.Entries.FirstOrDefault(e => e.Name.Length > 0);
				if (entry == null)
				{
					throw new InvalidDataException("the ZIP container has no file entry");
				}
				using (Stream zip = entry.Open())
				using (var output = new MemoryStream())
				{
					zip.CopyTo(output);
					return output.ToArray();
				}
			}
		}

		private static bool IsZip(byte[] data)
		{
			return data.Length >= 4 && data[0] == 0x50 && data[1] == 0x4b && data[2] == 0x03 && data[3] == 0x04;
		}

		private static string DecodeError(byte[] data, CCloud_ClientFileDownload_Response body, string remoteName, string kind)
		{
			return Texts.Say(
				"云端存档内容解码失败（" + kind + "，HTTP " + data.Length + " 字节，云端 " + body.file_size + " 字节）：",
				"The cloud save could not be decoded (" + kind + ", HTTP " + data.Length + " bytes, cloud " + body.file_size + " bytes): ") +
				BaseName(remoteName);
		}

		private static async Task UploadFile(LocalFile local, ulong batch)
		{
			string localPath = Path.Combine(SavesFolder, local.Name);
			byte[] plain = File.ReadAllBytes(localPath);
			byte[] container = CloudContainerBytes(local.Name, plain);
			byte[] data = container;
			string remoteName = CloudName(local.Name);
			var request = new CCloud_ClientBeginFileUpload_Request
			{
				appid = Session.App,
				file_size = (uint)data.Length,
				raw_file_size = (uint)plain.Length,
				file_sha = Sha1(plain),
				time_stamp = (ulong)Unix(File.GetLastWriteTimeUtc(localPath)),
				filename = remoteName,
				platforms_to_sync = uint.MaxValue,
				cell_id = Session.CellId,
				can_encrypt = true,
				upload_batch_id = batch,
			};
			var begin = Session.CloudService.ClientBeginFileUpload(request).ToTask().GetAwaiter().GetResult();
			if (begin.Result != EResult.OK)
			{
				throw new Exception(Texts.Say("申请 Steam 云上传通道失败：", "Steam did not open an upload channel: ") + begin.Result);
			}
			if (begin.Body.encrypt_file)
			{
				data = Encrypt(container);
			}
			WorkshopLog.Write("cloud: upload channel " + local.Name + ": " +
				(begin.Body.encrypt_file ? "encrypted " : "plain ") + data.Length +
				", container " + container.Length + ", raw " + plain.Length +
				", blocks " + begin.Body.block_requests.Count);
			bool sent = false;
			try
			{
				for (int index = 0; index < begin.Body.block_requests.Count; index++)
				{
					ClientCloudFileUploadBlockDetails block = begin.Body.block_requests[index];
					ulong offset = block.block_offset;
					uint length = block.block_length;
					if (block.explicit_body_data != null)
					{
						if (block.explicit_body_data.Length != length)
						{
							throw new InvalidDataException("Steam upload block " + index + " explicit body is " +
								block.explicit_body_data.Length + " bytes but expects " + length);
						}
					}
					else if (offset > (ulong)data.Length || (ulong)length > (ulong)data.Length - offset)
					{
						throw new InvalidDataException("Steam upload block " + index + " wants bytes " + offset + "+" + length +
							" outside the " + data.Length + "-byte body");
					}

					byte[] body = block.explicit_body_data ?? data.Skip((int)offset).Take((int)length).ToArray();
					HttpMethod method = block.http_method == 1 ? HttpMethod.Get
						: block.http_method == 2 ? HttpMethod.Head
						: block.http_method == 3 ? HttpMethod.Post
						: block.http_method == 4 ? HttpMethod.Put
						: block.http_method == 5 ? HttpMethod.Delete
						: HttpMethod.Put;
					WorkshopLog.Write("cloud: upload block " + (index + 1) + "/" + begin.Body.block_requests.Count +
						": " + method.Method + " " + offset + "+" + length + " to " + block.url_host +
						(block.use_https ? " https" : " http") + " explicit " + (block.explicit_body_data != null ? "yes" : "no") +
						" headers " + block.request_headers.Count);
					byte[] response = await Http(new HttpRequestMessage(method, Url(block.url_host, block.url_path, block.use_https)),
						block.request_headers, body);
					sent = true;
					WorkshopLog.Write("cloud: upload block done " + (index + 1) + "/" + begin.Body.block_requests.Count +
						": response " + response.Length);
				}
				await CommitUpload(remoteName, Sha1(plain), true);
			}
			catch (Exception)
			{
				if (sent)
				{
					await CommitUpload(remoteName, Sha1(plain), false);
				}
				throw;
			}
		}

		private static byte[] CloudContainerBytes(string name, byte[] plain)
		{
			using (var input = new MemoryStream())
			{
				using (var archive = new ZipArchive(input, ZipArchiveMode.Create, true))
				{
					ZipArchiveEntry entry = archive.CreateEntry(name, CompressionLevel.Optimal);
					using (Stream target = entry.Open())
					{
						target.Write(plain, 0, plain.Length);
					}
				}
				return input.ToArray();
			}
		}

		private static async Task CommitUpload(string remoteName, byte[] sha, bool success)
		{
			var request = new CCloud_ClientCommitFileUpload_Request
			{
				transfer_succeeded = success,
				appid = Session.App,
				file_sha = sha,
				filename = remoteName,
			};
			var response = await Session.CloudService.ClientCommitFileUpload(request).ToTask();
			if (success)
			{
				if (response.Result != EResult.OK || !response.Body.file_committed)
				{
					throw new Exception(Texts.Say("Steam 没有确认云文件提交：", "Steam did not confirm the cloud upload: ") + response.Result);
				}
				WorkshopLog.Write("cloud: upload committed " + BaseName(remoteName));
			}
			else
			{
				WorkshopLog.Write("cloud: upload failure commit " + BaseName(remoteName) + ": " + response.Result);
			}
		}

		private static async Task CompleteBatch(ulong batch, EResult result)
		{
			try
			{
				await Session.CloudService.CompleteAppUploadBatchBlocking(new CCloud_CompleteAppUploadBatch_Request
				{
					appid = Session.App,
					batch_id = batch,
					batch_eresult = (uint)result,
				}).ToTask();
				WorkshopLog.Write("cloud: upload batch complete " + batch + ": " + result);
			}
			catch (Exception e)
			{
				WorkshopLog.Write("cloud: upload batch complete " + batch + " failed: " + e.Message);
			}
			finally
			{
				ClearActiveBatch(batch);
			}
		}

		private static async Task<ulong> BeginBatch(IEnumerable<string> remoteNames)
		{
			string[] names = remoteNames.ToArray();
			CCloud_BeginAppUploadBatch_Request NewRequest()
			{
				var request = new CCloud_BeginAppUploadBatch_Request
				{
					appid = Session.App,
					machine_name = OperatingSystem.IsIOS() ? "Port17-iOS" : "Port17",
					client_id = 0,
				};
				foreach (string remoteName in names)
				{
					request.files_to_upload.Add(remoteName);
				}
				return request;
			}

			await SignalAppLaunch(true);
			var response = Session.CloudService.BeginAppUploadBatch(NewRequest()).ToTask().GetAwaiter().GetResult();
			if (response.Result != EResult.OK)
			{
				WorkshopLog.Write("cloud: upload batch begin failed: " + response.Result + "; clearing the old session");
				await SignalAppLaunch(true);
				ulong stale = ReadActiveBatch();
				if (stale != 0)
				{
					WorkshopLog.Write("cloud: closing the remembered upload batch " + stale);
					await CompleteBatch(stale, EResult.Fail);
				}
				await Task.Delay(500);
				response = Session.CloudService.BeginAppUploadBatch(NewRequest()).ToTask().GetAwaiter().GetResult();
			}
			if (response.Result != EResult.OK || response.Body.batch_id == 0)
			{
				throw new Exception(Texts.Say("申请 Steam 云上传批次失败：", "Starting the Steam Cloud upload batch failed: ") + response.Result);
			}
			WriteActiveBatch(response.Body.batch_id);
			WorkshopLog.Write("cloud: upload batch begin " + response.Body.batch_id + ": " + names.Length + " file(s)");
			return response.Body.batch_id;
		}

		private static async Task SignalAppLaunch(bool ignorePending)
		{
			var request = new CCloud_AppLaunchIntent_Request
			{
				appid = Session.App,
				machine_name = OperatingSystem.IsIOS() ? "Port17-iOS" : "Port17",
				client_id = 0,
				ignore_pending_operations = ignorePending,
				os_type = (int)Session.OsType,
			};
			var response = Session.CloudService.SignalAppLaunchIntent(request).ToTask().GetAwaiter().GetResult();
			if (response.Result != EResult.OK)
			{
				WorkshopLog.Write("cloud: app launch intent failed: " + response.Result);
				return;
			}
			WorkshopLog.Write("cloud: app launch intent ok, pending " + response.Body.pending_remote_operations.Count);
			foreach (CCloud_PendingRemoteOperation operation in response.Body.pending_remote_operations.Take(8))
			{
				WorkshopLog.Write("cloud: pending operation " + operation.operation + " machine " + operation.machine_name +
					" client " + operation.client_id + " age " +
					Math.Max(0, DateTimeOffset.UtcNow.ToUnixTimeSeconds() - (long)operation.time_last_updated) + "s");
			}
		}

		private static string ActiveBatchFile => Path.Combine(Session.PrivateDir, "cloud-upload-batch");

		private static ulong ReadActiveBatch()
		{
			try
			{
				string text = File.ReadAllText(ActiveBatchFile).Trim();
				return ulong.TryParse(text, out ulong batch) ? batch : 0;
			}
			catch
			{
				return 0;
			}
		}

		private static void WriteActiveBatch(ulong batch)
		{
			try
			{
				File.WriteAllText(ActiveBatchFile, batch.ToString(CultureInfo.InvariantCulture));
			}
			catch (Exception e)
			{
				WorkshopLog.Write("cloud: could not remember upload batch: " + e.Message);
			}
		}

		private static void ClearActiveBatch(ulong batch)
		{
			if (batch == 0 || ReadActiveBatch() != batch)
			{
				return;
			}
			try
			{
				File.Delete(ActiveBatchFile);
			}
			catch (Exception e)
			{
				WorkshopLog.Write("cloud: could not clear upload batch: " + e.Message);
			}
		}

		private static string Url(string host, string path, bool https)
		{
			if (string.IsNullOrEmpty(host) || string.IsNullOrEmpty(path))
			{
				throw new InvalidDataException(Texts.Say("Steam 没有给出文件地址。", "Steam did not give a file URL."));
			}
			return (https ? "https://" : "http://") + host + path;
		}

		private static async Task<byte[]> Http(HttpRequestMessage request, IEnumerable<CCloud_ClientFileDownload_Response.HTTPHeaders> headers, byte[] body = null)
		{
			foreach (var header in headers)
			{
				request.Headers.TryAddWithoutValidation(header.name, header.value);
			}
			if (body != null)
			{
				request.Content = new ByteArrayContent(body);
			}
			using (HttpResponseMessage response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead))
			{
				byte[] data = await response.Content.ReadAsByteArrayAsync();
				if (!response.IsSuccessStatusCode)
				{
					throw new HttpRequestException(Texts.Say("Steam 云传输 HTTP ", "Steam Cloud transfer HTTP ") + (int)response.StatusCode);
				}
				data = DecodeHttpBody(data, response.Content.Headers.ContentEncoding);
				return data;
			}
		}

		private static byte[] DecodeHttpBody(byte[] data, IEnumerable<string> encodings)
		{
			if (data.Length >= 2 && data[0] == 0x1f && data[1] == 0x8b)
			{
				return Gzip(data);
			}
			string encoding = encodings?.FirstOrDefault(e => string.Equals(e, "gzip", StringComparison.OrdinalIgnoreCase) ||
				string.Equals(e, "deflate", StringComparison.OrdinalIgnoreCase));
			if (string.Equals(encoding, "gzip", StringComparison.OrdinalIgnoreCase))
			{
				return Gzip(data);
			}
			if (string.Equals(encoding, "deflate", StringComparison.OrdinalIgnoreCase))
			{
				using (var input = new MemoryStream(data))
				using (var deflate = new DeflateStream(input, CompressionMode.Decompress))
				using (var output = new MemoryStream())
				{
					deflate.CopyTo(output);
					return output.ToArray();
				}
			}
			return data;
		}

		private static byte[] Gzip(byte[] data)
		{
			using (var input = new MemoryStream(data))
			using (var gzip = new GZipStream(input, CompressionMode.Decompress))
			using (var output = new MemoryStream())
			{
				gzip.CopyTo(output);
				return output.ToArray();
			}
		}

		private static async Task<byte[]> Http(HttpRequestMessage request, IEnumerable<ClientCloudFileUploadBlockDetails.HTTPHeaders> headers, byte[] body)
		{
			// ByteArrayContent owns Content-Length. Steam's block list can also carry entity headers; those
			// belong on HttpContent.Headers, not HttpRequestMessage.Headers, or the CDN can reject the write.
			request.Content = new ByteArrayContent(body);
			foreach (var header in headers)
			{
				string name = header.name ?? "";
				if (uploadIgnoredHeaders.Contains(name))
				{
					continue;
				}
				if (uploadContentHeaders.Contains(name))
				{
					request.Content.Headers.TryAddWithoutValidation(name, header.value);
				}
				else
				{
					request.Headers.TryAddWithoutValidation(name, header.value);
				}
			}
			using (HttpResponseMessage response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead))
			{
				byte[] data = await response.Content.ReadAsByteArrayAsync();
				if (!response.IsSuccessStatusCode)
				{
					throw new HttpRequestException(Texts.Say("Steam 云传输 HTTP ", "Steam Cloud transfer HTTP ") + (int)response.StatusCode);
				}
				return data;
			}
		}

		private static byte[] Decrypt(byte[] data)
		{
			byte[] aes = EncryptionKey();
			if (data.Length < 32 || data.Length % 16 != 0)
			{
				throw new InvalidDataException(Texts.Say("云端加密文件长度不对。", "The encrypted cloud file has an invalid length."));
			}
			byte[] encryptedIv = data.Take(16).ToArray();
			byte[] iv = MakeAes(CipherMode.ECB).CreateDecryptor(aes, null).TransformFinalBlock(encryptedIv, 0, 16);
			byte[] encryptedBody = data.Skip(16).ToArray();
			return MakeAes(CipherMode.CBC, PaddingMode.PKCS7).CreateDecryptor(aes, iv).TransformFinalBlock(encryptedBody, 0, encryptedBody.Length);
		}

		private static byte[] Encrypt(byte[] plain)
		{
			byte[] aes = EncryptionKey();
			byte[] iv = RandomNumberGenerator.GetBytes(16);
			byte[] encryptedIv = MakeAes(CipherMode.ECB).CreateEncryptor(aes, null).TransformFinalBlock(iv, 0, 16);
			byte[] encryptedBody = MakeAes(CipherMode.CBC, PaddingMode.PKCS7).CreateEncryptor(aes, iv).TransformFinalBlock(plain, 0, plain.Length);
			return encryptedIv.Concat(encryptedBody).ToArray();
		}

		private static Aes MakeAes(CipherMode mode, PaddingMode padding = PaddingMode.None)
		{
			var aes = Aes.Create();
			aes.KeySize = 256;
			aes.BlockSize = 128;
			aes.Mode = mode;
			aes.Padding = padding;
			return aes;
		}

		private static byte[] EncryptionKey()
		{
			if (key != null)
			{
				return key;
			}
			var response = Session.CloudService.GetClientEncryptionKey(new CCloud_GetClientEncryptionKey_Request()).ToTask().GetAwaiter().GetResult();
			if (response.Result != EResult.OK || response.Body.key == null || response.Body.key.Length != 32)
			{
				throw new Exception(Texts.Say("获取 Steam 云加密密钥失败：", "Getting the Steam Cloud encryption key failed: ") + response.Result);
			}
			key = response.Body.key;
			WorkshopLog.Write("cloud: encryption key ready");
			return key;
		}

		private static string FileSha(string file)
		{
			using (var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
			using (var sha = SHA1.Create())
			{
				return Convert.ToHexString(sha.ComputeHash(stream)).ToLowerInvariant();
			}
		}

		private static string NormalizeSha(string sha)
		{
			return (sha ?? "").Trim().ToLowerInvariant();
		}

		private static byte[] Sha1(byte[] data)
		{
			using (var sha = SHA1.Create())
			{
				return sha.ComputeHash(data);
			}
		}

		private static string Hex(byte[] data)
		{
			return data == null || data.Length == 0 ? "-" : Convert.ToHexString(data).ToLowerInvariant();
		}

		private static string BuildReply(Dictionary<string, object> req, List<CloudFile> cloudFiles, string problem, string result = null)
		{
			var sb = new StringBuilder("{\"ok\":true,\"busy\":").Append(Busy ? "true" : "false");
			sb.Append(",\"message\":").Append(Launcher.Q(Message));
			sb.Append(",\"result\":").Append(Launcher.Q(result ?? ""));
			sb.Append(",\"error\":").Append(Launcher.Q(problem ?? ""));
			sb.Append(",\"folder\":").Append(Launcher.Q(SavesFolder));
			if (cloudFiles != null)
			{
				Dictionary<string, LocalFile> local;
				try
				{
					local = LocalSaves().ToDictionary(f => f.Name, StringComparer.OrdinalIgnoreCase);
				}
				catch
				{
					local = new Dictionary<string, LocalFile>(StringComparer.OrdinalIgnoreCase);
				}
				HashSet<string> seen = new HashSet<string>(cloudFiles.Select(f => BaseName(f.Name)), StringComparer.OrdinalIgnoreCase);
				var files = new List<(string name, CloudFile cloud, LocalFile local)>();
				foreach (CloudFile file in cloudFiles)
				{
					string name = BaseName(file.Name);
					files.Add((name, file, local.GetValueOrDefault(name)));
				}
				foreach (LocalFile file in local.Values.Where(f => !seen.Contains(f.Name)).OrderBy(f => f.Name, StringComparer.OrdinalIgnoreCase))
				{
					files.Add((file.Name, null, file));
				}
				sb.Append(",\"files\":[");
				for (int at = 0; at < files.Count; at++)
				{
					var (name, cloud, save) = files[at];
					if (at > 0)
					{
						sb.Append(',');
					}
					sb.Append("{\"name\":").Append(Launcher.Q(name));
					sb.Append(",\"cloudSize\":").Append(cloud?.Size ?? 0);
					sb.Append(",\"localSize\":").Append(save?.Size ?? 0);
					sb.Append(",\"cloudTime\":").Append(cloud?.Timestamp ?? 0);
					sb.Append(",\"localTime\":").Append(save == null ? 0 : Unix(save.Time));
					sb.Append(",\"state\":\"").Append(cloud == null ? "localOnly" : save == null ? "cloudOnly"
						: string.Equals(cloud.Sha ?? "", save.Sha ?? "", StringComparison.OrdinalIgnoreCase) ? "same"
						: cloud.Timestamp > (ulong)Unix(save.Time) ? "cloudNewer" : "localNewer").Append("\"}");
				}
				sb.Append(']');
			}
			return sb.Append('}').ToString();
		}

		private static string Message
		{
			get
			{
				lock (gate)
				{
					return message;
				}
			}
		}
	}
}
