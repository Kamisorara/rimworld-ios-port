# Steam Cloud Saves (0.4.99, 2027-01-01)

## Interface

- Tools page: "Steam Cloud saves" opens an adaptive `UITableView` with compare, pull all, and push
  all in the table header. Cards fill narrow windows with 16pt side insets and center at up to 820pt
  on wide windows. Selective transfers use the existing `names` bridge argument.
- Launcher bridge ops: `cloudStatus`, `cloudPull`, and `cloudPush`. `cloudPush` first answers
  `needsForce=true` when a same-named cloud save has a different SHA; the native page asks before
  retrying with `force=true`.
- Operations use the existing SteamKit2 sign-in. If no remembered sign-in can go online, the reply
  points the player to the Steam page instead of asking for a password inside the transfer.

## Mapping

RimWorld's Windows Auto-Cloud names omit the `LocalLow` root. The mobile mapping is therefore:

```text
phone: <engine Documents>/AppData/LocalLow/Ludeon Studios/RimWorld by Ludeon Studios/Saves/<save>.rws
cloud: %WinAppDataLocalLow%Ludeon Studios/RimWorld by Ludeon Studios/Saves/<save>.rws
```

The list only treats files under that prefixed token path and ending in `.rws` as saves. A bare
`Ludeon Studios/...` name remains accepted when reading old objects, but new uploads use Steam's
Windows token form. The 0.4.94 device log and `userdata/<account>/294100/remotecache.vdf` both
show the `%WinAppDataLocalLow%` prefix.

The engine's wrapper can put its Documents under Port17's `Documents/Data/Application/...`; deriving the
saves root from `AppContext.BaseDirectory` follows that wrapper. 0.4.93 used Port17's outer Documents and
therefore copied pulled saves where RimWorld did not read them. 0.4.94 moves any old-path `.rws` files to
the engine's path once, without replacing a file already there.

## Transfer

- Enumerate: `Cloud.EnumerateUserFiles#1`.
- Download: `Cloud.ClientFileDownload#1`, then HTTP GET from the returned object URL.
- `HttpClient` does not silently transport-decompress the response. The body is decoded by response
  `Content-Encoding` so ordinary HTTP compression cannot hide the cloud payload.
- Steam can store the cloud object as a single-entry ZIP. When `raw_file_size` differs from
  `file_size` and the payload starts with `PK\3\4`, unpack the first real ZIP entry before
  decryption/verification.
- Upload: one `Cloud.BeginAppUploadBatch#1` declares every file selected by a push; each file then
  uses `Cloud.ClientBeginFileUpload#1`, HTTP block uploads, and `Cloud.ClientCommitFileUpload#1`.
  The push closes the same batch with `Cloud.CompleteAppUploadBatchBlocking#1`, using `OK` after all
  files commit and `Fail` after any exception. Without that failure path, Steam can retain a pending
  batch and reject the next push with `TooManyPending`.
- Upload block bodies are bounds-checked against the encrypted file. Entity headers returned by Steam
  (`Content-Type`, MD5/range-like headers, and so on) are set on `HttpContent.Headers`; `Content-Length`,
  `Host`, `Connection`, `Expect`, and `Transfer-Encoding` are left to `HttpClient`/`ByteArrayContent`.
  Block method, byte range, host, transport, explicit-body flag, header count, and response length are
  logged without header values.
- Download SHA-1 is verified against the response. Plain objects are accepted only when their SHA-1
  matches; otherwise the client-side encrypted container is used. Uploads also send SHA-1.
- The workshop log records the cloud page count, matching save count, selected pull count, target folder,
  and pulled/skipped totals. Download records HTTP/stored/raw byte counts, encryption flag, and SHA.
  When no returned cloud name matches RimWorld's saves, the first twelve cloud paths are logged so a
  prefix mismatch is diagnosable without exporting cloud metadata.

## Encryption

`Cloud.GetClientEncryptionKey#1` returns the account's 32-byte key. The observed container is:

1. 16-byte CBC IV, encrypted with AES-256-ECB under the same key;
2. remaining body, AES-256-CBC with PKCS7 padding and that decrypted IV.

Upload encrypts in reverse with a fresh random IV. Steam's request can still demand another mode;
that upload is refused rather than guessing.

## Safety

- Pull replaces local saves only after an explicit confirmation. A changed local save is copied to
  `Library/Application Support/Port17/steam/cloud-backups/<UTC timestamp>/`.
- Push downloads all old cloud objects being replaced before opening the batch and backs them up in
  the same folder.
- Identical files are skipped instead of rewritten.
- While a cloud transfer runs, `Launcher.close` returns busy and keeps the bridge open until it ends.

## Evidence

RimWorld's local Steam remote cache at `userdata/<account>/294100/remotecache.vdf` has save entries
such as `Ludeon Studios/RimWorld by Ludeon Studios/Saves/Autosave-1.rws`, which fixes the cloud
prefix. The matching files in `userdata/<account>/294100/ac/...` are plain RimWorld saves whose byte
sizes and SHA-1 values match `remotecache.vdf`; they start with UTF-8 BOM plus XML. The 0.4.96
device log shows Steam serves the same object as 2,158,833 stored bytes with `raw_file_size` 13,148,574
and SHA-1 `71abfb92...77f7e`. The DST mobile reverse notes in
`DST_MOBIOLE_PC/docs/DSTM_STEAM_KLEI_ACCOUNT.md` show the
same `Cloud.*#1` client protocol and backup-then-replace shape; this implementation is RimWorld's
own mapping and does not copy DST save formats.
