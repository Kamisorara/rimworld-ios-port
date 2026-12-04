// The game's one-file install: Documents/port17-game.zip (the game folder packed on the PC)
// unpacks itself into Documents/game on first launch — a single drag-and-drop instead of a
// thousand small files through the Files app.
//
// The unpacker is a small reader of the zip's central directory (stored and deflate entries,
// which is everything PC zips contain; zip64 is not needed under 4 GB). Deflate decompression
// is the system libz's raw inflate. Paths are made safe (no absolute, no ".."): a zip is data
// from outside. Entry names are read as written (bit 11) or, for a zipper on a Chinese Windows
// that wrote them in GBK, turned into UTF-8; a name that cannot be read fails the whole archive
// instead of being cut. The install is atomic enough for its purpose: a staging directory is
// renamed into place only after the launcher's dll is seen in it. scripts/unzip-test/run.py
// runs the reader on a Windows host against zips written for these cases.
#ifndef PORT17_UNZIP_H
#define PORT17_UNZIP_H

// Unpacks zipPath into destDir (made if missing). Returns 0, or an errno-style negative.
int port17_unzip(const char *zipPath, const char *destDir);

// The whole install step of the engine mode: a present Documents/port17-game.zip becomes
// Documents/game. The old game folder, if any, steps aside during the placement and is
// DELETED once the new one is in place — the player data it held (Mods, knob files) is
// moved into the new game first, and no game.previous is kept across updates (0.4.63).
// The zip itself is deleted once installed (0.4.62). On the main thread the unpacking
// runs on a thread of its own while the main run loop keeps pumping (iOS's launch
// watchdog); elsewhere it is done inline. Returns 0 when Documents/game is ready after
// the call (also when it already was), negative when something is missing or failed (the
// log says what).
int port17_install_game_zip(const char *home);

// Deletes the stale Documents/port17-game.zip.installed record older builds kept after an
// install (the rename stopped in 0.4.62; the zip is deleted now). A missing file is fine —
// call it freely at startup. This never touches a waiting port17-game.zip: an uninstalled
// package must stay until it installs.
void port17_forget_installed_zip(const char *home);

// Cold-start sweep of a game.previous left by an older build: removed only when the
// current game is complete and set up (rewrite stamp present) and no port17-game.zip is
// waiting — in every other state the previous copy is the fallback for a failed install.
// A missing directory is fine — call it freely at startup.
void port17_prune_previous(const char *home);

// The reader's mirror for the export side: packs srcDir (recursively, regular files only)
// into destZip as STORE entries (the saves are gzip inside already, the log is text — a
// container, not compression, is what's needed). Names are UTF-8 (bit 11). Returns the
// number of files packed, or a negative when something failed (a half-written zip is
// removed). Not for more than 4 GB or 32767 files — zip64 numbers, which we don't write.
int port17_zip_tree(const char *srcDir, const char *destZip);

#endif
