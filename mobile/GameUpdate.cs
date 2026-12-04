using System;
using System.IO;
using System.IO.Compression;
using System.Text;
using RimWorld;
using UnityEngine;
using Verse;

namespace PortMobile
{
	/// <summary>
	/// 重新导入游戏（iOS，0.4.60）：手机上直接换 / 更新游戏版本，不用回电脑。选项页的按钮 →
	/// 系统文件选择器选一个游戏包 zip → 原生整文件拷成 Documents/port17-game.zip（进度走
	/// ModImport.state 同一份协议）→ 提示重启。重启后 main.m 的 port17_install_game_zip 自动
	/// 解压换版（旧 game 挪 game.previous，Mods 与设备端旋钮文件挪进新版——unzip.c），新版没有
	/// 改写戳就自动跑 setup，然后进引擎。存档在 Documents/AppData、创意工坊登录在
	/// Library/Application Support，都不在 game 里，天然不受换版影响。
	///
	/// 只在 iOS 出现（安卓的同源层没有这个原生入口，保持安卓行为不变）。没有 Harmony 补丁：
	/// 行挂在 Counters.OptionRow（选项接口页，移植版自己的行都在那）。
	/// </summary>
	internal static class GameUpdate
	{
		[System.Runtime.InteropServices.DllImport("glfw")] private static extern int glfwAndroidFilesDir(byte[] path, int size);
		[System.Runtime.InteropServices.DllImport("glfw")] private static extern int glfwAndroidPickGameZip();
		[System.Runtime.InteropServices.DllImport("glfw")] private static extern int glfwAndroidRestart();

		private const string ZipName = "port17-game.zip";

		private static string DocumentsDir()
		{
			var buffer = new byte[600];
			int n = glfwAndroidFilesDir(buffer, buffer.Length);
			if (n <= 0)
			{
				return null;
			}
			int end = Math.Min(n, buffer.Length - 1);
			return Encoding.UTF8.GetString(buffer, 0, end);
		}

		/// <summary>Counters.OptionRow（选项接口页）里的一行：按钮，iOS 才显示。</summary>
		public static void OptionRow(Listing_Standard listing)
		{
			if (!OperatingSystem.IsIOS())
			{
				return;
			}
			Rect row = listing.GetRect(30f);
			if (Widgets.ButtonText(row, Texts.Chinese ? "重新导入游戏…" : "Reimport the game..."))
			{
				Ask();
			}
			TooltipHandler.TipRegion(row, Texts.Chinese
				? "从手机里选一个游戏包 zip 换成新版本（电脑上更新 RimWorld 后重新打包，或隔空投送/网盘传过来的包）。存档和创意工坊登录不受影响，已装的 mod 与设置会保留。"
				: "Pick a game archive zip to switch the game to another version (repacked on the PC after RimWorld updated, or sent over by AirDrop / a cloud drive). Saves and the Steam sign-in are untouched; installed mods and the settings stay.");
		}

		/// <summary>先讲清楚这是什么、影响什么，再开系统选择器。</summary>
		private static void Ask()
		{
			string text = Texts.Chinese
				? "选一个游戏包 zip（电脑上 Steam 版 RimWorld 游戏文件夹打的包，或 pack-game-zip.py 打的 port17-game.zip）。\n\n安装会替换现在的游戏：\n\n• 存档与创意工坊登录不受影响\n• 已装的 mod 和设置会保留\n• 装完第一次打开会重新准备游戏文件（约半分钟），app 会自动关闭，再打开一次进游戏\n\n当前游戏：" + VersionControl.CurrentVersionString
					+ "，这个移植版按 RimWorld " + BuiltFor.Version + " 准备。"
				: "Pick a game archive zip (the RimWorld game folder packed on the PC, or a port17-game.zip from pack-game-zip.py).\n\nInstalling replaces the game:\n\n• Saves and the Steam Workshop sign-in are untouched\n• Installed mods and the settings stay\n• The first opening re-prepares the game files (about half a minute), the app closes by itself, open it once more to play\n\nThe game now is " + VersionControl.CurrentVersionString
					+ "; this port is made for RimWorld " + BuiltFor.Version + ".";
			Find.WindowStack.Add(new Dialog_MessageBox(text,
				Texts.Chinese ? "选游戏包…" : "Pick the archive...", Pick,
				Texts.Chinese ? "取消" : "Cancel", null,
				Texts.Chinese ? "重新导入游戏" : "Reimport the game"));
		}

		/// <summary>开选择器（原生把选中的 zip 拷成 Documents/port17-game.zip，进度写 ModImport.state）。</summary>
		private static void Pick()
		{
			try
			{
				string documents = DocumentsDir() ?? throw new InvalidOperationException(Texts.Chinese ? "找不到 Documents 目录" : "the Documents folder is unknown");
				// 上一轮留在状态文件里的 Done（mod 导入的）会让下面的窗口一帧就收场：先删。
				File.Delete(Path.Combine(documents, "ModImport.state"));
				File.Delete(Path.Combine(documents, ZipName + ".part"));
				if (glfwAndroidPickGameZip() == 0)
				{
					throw new InvalidOperationException(Texts.Chinese ? "上一次选择还没结束，等它完成后再试" : "the previous pick is still running; wait for it to finish first");
				}
				Find.WindowStack.Add(new PickWindow());
			}
			catch (Exception e)
			{
				Console.WriteLine("[mobile] game update: could not open the file chooser: " + e);
				Find.WindowStack.Add(new Dialog_MessageBox((Texts.Chinese ? "打不开系统的文件选择界面：" : "The system's file chooser could not be opened: ") + e.Message));
			}
		}

		/// <summary>選择与拷贝期间的窗口：轮询 ModImport.state，结束就交给收尾对话。</summary>
		private sealed class PickWindow : Window
		{
			private const int Choosing = 1, Copying = 2, Done = 3, Failed = 4, Cancelled = 5;
			private int state = Choosing, files;
			private long bytes;
			private float nextLook;
			private bool finished;

			public PickWindow()
			{
				forcePause = true;
				absorbInputAroundWindow = true;
				closeOnAccept = false;
				closeOnCancel = false;
				closeOnClickedOutside = false;
				doCloseX = false;
				draggable = false;
			}

			public override Vector2 InitialSize => new Vector2(560f, 180f);

			public override void DoWindowContents(Rect inRect)
			{
				if (Time.realtimeSinceStartup >= nextLook)
				{
					nextLook = Time.realtimeSinceStartup + 0.2f;
					Poll();
				}
				Text.Font = GameFont.Small;
				Text.Anchor = TextAnchor.MiddleCenter;
				string line = state == Copying
					? (Texts.Chinese ? $"正在拷贝游戏包…{bytes / 1048576f:F1} MB" : $"Copying the game archive... {bytes / 1048576f:F1} MB")
					: (Texts.Chinese ? "请在系统的文件选择界面里选择游戏包 zip……" : "Choose the game archive zip in the system's file chooser...");
				Widgets.Label(new Rect(inRect.x, inRect.y, inRect.width, inRect.height - 34f), line);
				Text.Anchor = TextAnchor.UpperLeft;
				if (Widgets.ButtonText(new Rect(inRect.xMax - 110f, inRect.yMax - 32f, 110f, 32f), Texts.Chinese ? "取消" : "Cancel"))
				{
					Console.WriteLine("[mobile] game update: pick window closed while state " + state);
					finished = true;
					Close(false);
				}
			}

			private void Poll()
			{
				if (finished || !ModImport.ReadState(out int now, out files, out bytes, out string message))
				{
					return;
				}
				state = now;
				if (state == Done)
				{
					finished = true;
					Close(false);
					if (files <= 0)
					{
						Find.WindowStack.Add(new Dialog_MessageBox(Texts.Chinese
							? "选的文件不是 zip——游戏包是一个 .zip 文件（不用解压）。"
							: "What you picked is not a zip — a game archive is one .zip file (do not unpack it)."));
					}
					else
					{
						Finish();
					}
				}
				else if (state == Failed)
				{
					finished = true;
					Close(false);
					Find.WindowStack.Add(new Dialog_MessageBox((Texts.Chinese ? "拷贝游戏包时出错，还没有动现在的游戏：\n\n" : "Copying the game archive failed, the game now installed is untouched:\n\n") + (message ?? "")));
				}
				else if (state != Choosing && state != Copying)
				{
					// Cancelled: quietly.
					finished = true;
					Close(false);
				}
			}
		}

		/// <summary>包就位后的收尾：报两个版本，劝一次重启。先不关也没关系——下次打开 Port17 就会自动安装。</summary>
		private static void Finish()
		{
			string documents = DocumentsDir();
			string zip = Path.Combine(documents, ZipName);
			string inside = PeekZipVersion(zip);
			string versions = inside != null
				? (Texts.Chinese ? "包内游戏 " + inside + "，现在 " + VersionControl.CurrentVersionString + "。" : "The archive holds " + inside + "; the game now is " + VersionControl.CurrentVersionString + ".")
				: (Texts.Chinese ? "包内的版本没读出来（还是装这个包？安装时会校验是不是游戏文件）。现在 " + VersionControl.CurrentVersionString + "。" : "The version inside could not be read (install it anyway? The install checks that it is a game archive). The game now is " + VersionControl.CurrentVersionString + ".");
			string text = Texts.Chinese
				? "更新包已就位。" + versions + "\n\n完全关闭 Port17 再重新打开就自动安装（mod 与设置保留）。现在就关闭吗？"
				: "The update archive is in place. " + versions + "\n\nClose Port17 fully and open it again to install (mods and settings stay). Close it now?";
			long size = 0;
			try { size = new FileInfo(zip).Length; } catch { }
			Console.WriteLine("[mobile] game update: staged " + zip + " (" + (size / 1048576L) + " MB, inside: " + (inside ?? "?") + ")");
			Find.WindowStack.Add(new Dialog_MessageBox(text,
				Texts.Chinese ? "关闭并更新" : "Close and install", Restart,
				Texts.Chinese ? "先不" : "Not now", null,
				Texts.Chinese ? "更新包已就位" : "Update ready"));
		}

		/// <summary>干净退出（iOS 上重启 app 只能靠玩家再点一次图标）；重开即自动安装。</summary>
		private static void Restart()
		{
			Console.WriteLine("[mobile] game update: clean exit so the next opening installs the update");
			glfwAndroidRestart();
		}

		/// <summary>偷看包里的 Version.txt（根上，或 iOS 自带压缩套一层 game/ 的）：让玩家确认选对了包。</summary>
		private static string PeekZipVersion(string zip)
		{
			try
			{
				using var stream = File.OpenRead(zip);
				using var archive = new ZipArchive(stream, ZipArchiveMode.Read);
				foreach (string name in new[] { "Version.txt", "game/Version.txt" })
				{
					ZipArchiveEntry entry = archive.GetEntry(name);
					if (entry == null)
					{
						continue;
					}
					using var reader = new StreamReader(entry.Open());
					return reader.ReadLine()?.Trim();
				}
			}
			catch (Exception e)
			{
				Console.WriteLine("[mobile] game update: could not peek the archive: " + e.Message);
			}
			return null;
		}
	}
}
