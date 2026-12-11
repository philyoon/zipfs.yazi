# zipfs.yazi

[![test](https://github.com/philyoon/zipfs.yazi/actions/workflows/test.yml/badge.svg)](https://github.com/philyoon/zipfs.yazi/actions/workflows/test.yml)

A lightweight, 7zz-based archive filesystem for Yazi: enter zip, 7z, rar and tar files as
folders, edit zip and 7z in place, search them, and compress, extract and convert them
(encrypted archives included).

Plain Lua and `7zz`, nothing else to build or install. It uses Yazi's custom VFS
(`kind = "mount"`), so inside an archive Yazi's normal keys just work: preview, open, copy,
paste, rename, delete.

Tested on Yazi 26.9.1, on macOS and Linux (CI runs both). The custom VFS API is experimental upstream and may change.

## Formats

| Format | Browse, preview, open, copy out | Edit |
| --- | --- | --- |
| zip, and zips by another name: jar, war, ear, aar, apk, ipa, xpi, whl, nupkg, vsix, epub, cbz | yes | yes |
| 7z, cb7 | yes | yes |
| rar, cbr | yes | read-only (7zz can't write rar) |
| iso, cab | yes | read-only |
| tar | yes | read-only (7zz can't rewrite pax tars, the format macOS `tar` writes) |
| tar.gz, tgz, tar.bz2, tbz, tbz2, tar.xz, txz, tar.zst, tzst | yes | read-only |

Editing a signed package (apk, ipa, jar) breaks its signature. dmg is left out: 7zz lists
the folders in it as files.

A compressed tar can't be read one file at a time, so the first visit decompresses the
inner tar into the cache. That takes as long as extracting the whole archive once and uses
as much disk space; later visits are fast.

## What works

- Enter an archive with `l`, walk its folders, leave with `h`.
- Preview files inside (text, images, anything Yazi previews), open them with your usual
  opener.
- Copy files out: yank inside the archive, paste outside. With `clipboard = true`, also
  paste into other apps (see Copying out to other apps).
- Non-ASCII names (Korean, Japanese, ...) and names with `[`, `*`, `?`. Names in an older
  code page, as in zips made on Windows, can be decoded with the `legacy_encoding` option
  (see Setup).
- Zips that leave out directory entries (`zip -D`).
- Zips made by macOS Finder: the `__MACOSX/` folder and `._name` files (Finder metadata)
  are hidden, and follow their item when you rename, delete or trash it.
- Check an archive for damage with `g t` (`plugin zipfs test`, which runs `7zz t`): on
  the hovered archive, or the one you are in.
- Edit zip and 7z: trash (`d`), delete (`D`), rename (`r`), new file (`a`), new folder (`a`
  with a trailing `/`). Trash extracts the item and moves it to the system trash before
  removing it from the archive, so it can be recovered as a normal file.
- Paste into zip and 7z: yank (`y`) or cut (`x`) outside, paste (`p`, or `P` to overwrite)
  inside. Folders and binary files work. A cut removes the source only after the copy
  succeeded.
- Save opened files back into zip and 7z (see below).
- Encrypted zip and 7z, including 7z with encrypted file names (see below).

Each edit rewrites the whole archive (that is how zip and 7z work), so on a large archive
every edit takes a moment. Deleting a folder with `D` rewrites it once per file inside;
trash (`d`) does it in one pass. Pasting rewrites it about twice per file: once for an
empty placeholder when the file is new, once when its content is complete.

### Saving opened files back

Your opener gets an extracted copy in the cache. When that copy is newer than its entry,
zipfs adds it back into the archive the next time Yazi looks at its folder:

- A terminal editor (blocking opener): right after you quit it.
- A GUI editor (VS Code etc.): when you switch back to the terminal (needs focus reporting,
  which most terminals have), or when you move to another folder.
- Edits Yazi never got to see: when you enter that archive again, or before the cache is
  cleaned (`g z` or the 7-day cleanup). If saving fails, the copy is kept and you get an
  error.

If the archive itself changes after you opened a file and ends up newer than your edit, the
archive wins and the edited copy is replaced. In read-only formats an edit stays in the
cached copy only.

### Encrypted archives

Pressing `l` on an encrypted archive asks for its password, and so does opening an
encrypted file inside when zipfs doesn't have it yet. A wrong password gets two more
tries; cancelling, or three wrong ones, leaves you outside. Then everything works as usual, edits included: added and saved files are
encrypted with the same password, AES zips stay AES, and a 7z with encrypted names keeps
them encrypted.

- The password stays in Yazi's memory only. It reaches `7zz` on stdin, never on the command
  line.
- Extracted copies in the cache are decrypted, so they live only while you are inside.
  The cache folder is private (0700); without `TMPDIR` it is `/tmp/yazi-zipfs-$USER`, and
  zipfs refuses one there that belongs to someone else.
- Leaving the archive (no tab is inside it any more) locks it: edits are saved, the
  decrypted copies and the listing are deleted, and the password is forgotten. Entering
  again asks again. Files yanked inside keep it unlocked until you yank something else,
  so they can still be pasted outside.
- Quitting with a key (`q`, `Q`, or Ctrl+C on the last tab) locks every archive first.
  If Yazi then asks whether to quit with tasks running and you say no, enter the archive
  again.
- If Yazi dies without that (killed, terminal closed), the next `l` on an archive deletes
  the copies it left. Edited copies that could not be saved stay until you enter that
  archive again, which saves them.
- `g z` forgets every password except those of archives still in use: open in a tab, or
  with files yanked out of them.
- An archive entered another way than `l` (for example `cd`) is listed, but its files
  can't be previewed until you enter it with `l` or open one of them.
- One password per archive: files with different passwords in one zip are not supported.

What this does not protect against:

- Copies other programs make. A file you open goes to your opener, and editors (backup
  and swap files), Quick Look, recent-file lists and Yazi's own preview cache (image and
  PDF thumbnails) may keep decrypted copies or renderings that zipfs doesn't know about
  and can't delete.
- Programs running as you. The cache is private to your user, not to Yazi, so they can
  read the decrypted copies while an archive is unlocked.
- Recovery from disk. Locking deletes files the normal way, without overwriting them;
  full-disk encryption (FileVault, LUKS) covers that.
- File names in a zip. The zip format encrypts contents only; a 7z made with a password
  (`compress --encrypt`, `save-as`) encrypts the names too.

### Compress and extract

- `plugin zipfs compress` packs the selected files (or the hovered one) into a new archive in
  the current folder. Yanked files are not used: `y` clears the selection, so with files
  yanked and nothing selected the prompt warns that only the hovered file goes in. It asks
  for the name, `.zip` by default; the extension picks the format: zip, 7z, tar, tar.gz,
  tar.bz2, tar.xz or tar.zst. `plugin zipfs -- compress 7z` starts with `.7z` instead. A
  name that is taken is offered with a number, as Yazi numbers pastes (`folder_1.zip`); a
  file you name that exists is replaced only after you confirm.
- `plugin zipfs -- compress --encrypt` asks for a password (twice) and encrypts the zip
  (AES-256) or 7z (file names too).
- When compress, extract or save-as is done, the cursor goes to what it made, but only if
  you are still in that folder on the same file: if you moved on, it stays where you are.
- Compress and extract clear the selection once they start (not when you cancel the name
  prompt), so `d` on the new archive deletes that archive, not the files that went into it.
- Files from the folder you are in go in under their own names. A selection kept across
  folders is stored relative to the folder that holds them all and the one you are in, as
  Yazi's own compress does: `src/b.txt` and `in/new.txt`, so two `n.txt` never clash.
- Finder litter inside the folders you compress (`.DS_Store`, `._name`, `Icon\r`) is left
  out. A file of that name you select yourself still goes in.
- `plugin zipfs extract` unpacks the selected archives (or the hovered one) beside them,
  asking for the password when needed. An archive with a single top-level item yields just
  that item; one with more gets a folder named after the archive. Names already taken get
  `_1`, `_2`, ... as in Yazi's paste. Finder metadata (`__MACOSX/`, `._name`) is left out.
  Files compressed on their own (`.gz`, `.bz2`, `.xz`, `.zst`, `.lzma`, `.Z`) come out as the
  file inside.
- `plugin zipfs save-as` writes the hovered archive, or the one you are in, into a new one:
  any readable format (rar, iso, tar.gz, ...) into zip, 7z or a tar, with a new password,
  or none (it asks before dropping one). Everything goes along, Finder metadata included,
  and edits not yet saved into the archive too. Saving under the archive's own name
  replaces it, which is how you change its password.
- Each of these runs is a job in Yazi's task list (`w`), with its progress in the status
  bar; making a tar shows none. A failed run stays in the list with the reason.
  Cancelling one there doesn't stop it (see [Limits](#limits)).

### Find

`plugin zipfs find`, inside an archive, lists every file and folder in it with
[fzf](https://github.com/junegunn/fzf), at any depth, and goes to the one you pick.

zip and 7z are made with `7zz`, tars with the system `tar` (7zz can't write zstd). Both
build into a temporary `name.zipfs.tmp` first (`name_1.zipfs.tmp` if that is taken), so
you can see it grow and a failed run leaves nothing half-written. Quitting Yazi while one runs stops it
and deletes the temporary file (or extract's temporary folder).

If a paste fails (for example the archive's folder is read-only), Yazi's task stays at
"0% - 0B / 0B" instead of reporting an error. It does the same for a read-only plain folder.
Nothing is lost: the source stays, and the archive is unchanged. Cancel the task from the
task list (`w`).

## Requirements

- `7zz` in `PATH`: `brew install sevenzip` on macOS; on Linux, the `7zip` package (link its
  `7z` as `7zz` if it doesn't install one). Yazi's own archive previewer uses it too.
- For `plugin zipfs find`: `fzf`.
- For `clipboard = true` on Linux: `wl-copy` (wl-clipboard) or `xclip`.
- For trash (`d`), one of: `trash` (built into macOS 14+, or trash-cli on Linux), `gio`
  (GLib), or `trash-put` (trash-cli). Without any of them, `D` still deletes.

## Setup

```sh
ya pkg add philyoon/zipfs
```

Then add these three pieces of config:

`~/.config/yazi/vfs.toml`

```toml
[archive.zip]
kind = "mount"
run  = "zipfs"
```

`~/.config/yazi/yazi.toml`

```toml
# Files inside a mount match none of the built-in mime fetchers, so without this
# there is no preview and no opener rule.
[[plugin.prepend_fetchers]]
url   = "archive://*"
run   = "zipfs"
prio  = "high"
group = "mime"
```

`~/.config/yazi/keymap.toml`

```toml
# Behaves like smart-enter, plus entering archives.
[[mgr.prepend_keymap]]
on   = "l"
run  = "plugin zipfs"
desc = "Enter directory or archive, or open file"

[[mgr.prepend_keymap]]
on   = ["g", "z"]
run  = "plugin zipfs clean"
desc = "Clear the zipfs cache"

[[mgr.prepend_keymap]]
on   = ["g", "t"]
run  = "plugin zipfs test"
desc = "Check the archive for damage"

[[mgr.prepend_keymap]]
on   = "C"
run  = "plugin zipfs compress"
desc = "Compress into an archive"

[[mgr.prepend_keymap]]
on   = ["g", "s"]
run  = "plugin zipfs save-as"
desc = "Save the archive as another format or password"

[[mgr.prepend_keymap]]
on   = ["g", "/"]
run  = "plugin zipfs find"
desc = "Find a file in the archive"
```

To extract with `o` (the "Extract here" entry Yazi offers for archives), point Yazi's
`extract` opener at zipfs in `~/.config/yazi/yazi.toml`:

```toml
[opener]
extract = [{ run = "ya emit plugin zipfs extract", desc = "Extract here", for = "unix" }]
```

Yazi picks this entry from a file's content, so it also offers it for files that are zips
inside (docx, pptx, xlsx) or that look like one while a cloud folder is still syncing
them in. zipfs goes by the name and opens those with your `open` opener instead.

### Names from Windows zips

Zips made on Windows, and tars from older systems, may store names in a code page instead
of UTF-8. Nothing in the archive says which one, so zipfs shows them garbled unless you
name it in `~/.config/yazi/init.lua`:

```lua
require("zipfs"):setup {
  legacy_encoding = "CP949", -- Korean; or "SHIFT_JIS", "GBK", "BIG5", "CP1252", ...
}
```

zipfs then decodes those names with `iconv` (any name `iconv -l` lists works). Only names
that aren't UTF-8 are touched; 7z archives always store UTF-8. Saving or renaming such an
entry stores its name as UTF-8. If a name doesn't decode in that encoding, the whole
archive shows as before.

### Copying out to other apps

Yazi's own paste reads yanked files through the archive, but other apps (Finder, a file
manager, a mail draft) need real files. Turn this on in `~/.config/yazi/init.lua`:

```lua
require("zipfs"):setup {
  clipboard = true,
}
```

Then every yank inside an archive also extracts the yanked files and folders and puts them
on the system clipboard, whatever your `y` is bound to (Yazi's `yank`, or a clipboard
plugin that ends in it). On macOS that is the pasteboard; on Linux, `wl-copy` (Wayland) or
`xclip`, as a `text/uri-list`.

- A cut (`x`) is left alone: pasting it elsewhere would copy, not move.
- Over 64 MB in all, nothing is put on the clipboard (a yank is often only for a paste
  inside Yazi), and a message says so.
- The copies live in the cache and are replaced by the next yank's. An encrypted
  archive's copies are deleted when it locks, so paste them before you leave it.

## How it works

- The code is split by who needs it: `main.lua` answers Yazi's VFS calls and the fetcher
  with `core.lua` (formats, 7zz, cache, listings, extraction) and `edit.lua` (changes);
  `cmds.lua` holds what only `plugin zipfs` runs (entering, passwords, locking, cleanup),
  so VFS calls don't load it; `pack.lua` holds compress, extract, save-as and find; `clip.lua`
  holds the clipboard copy. `state.lua` holds every `ya.sync`, since each file gets its
  own plugin state.
- URLs look like `archive://zip//abs/path/to/file.7z/inner/path` (the mount is called
  `zip` whatever the format).
- Listing comes from `7zz l -slt` and is cached in `$TMPDIR/yazi-zipfs/<a>-<v>.list`, where
  `<a>` hashes the archive's path and `<v>` its size and mtime, so editing the archive
  invalidates it.
- Entries are extracted to `$TMPDIR/yazi-zipfs/<a>-tree/`. Each extracted file is checked
  against the listing's size and mtime, so one edit doesn't throw away the rest. Each file's
  `backing` points there. Yazi 26.9.1 only allows `download` from SFTP, but previewers,
  `file --mime-type` and opener `%s` all read `backing`, so preview and open go through the
  extracted copy.
- The fetcher extracts files up to 64 MiB as you scroll. Bigger ones are extracted when
  you open them with `l`.
- Edits run `7zz d` / `7zz rn` / `7zz a` under a per-archive lock folder
  (`<a>-lock.lock`), because Yazi sends one call per file when deleting a folder, in
  parallel.
- Yazi writes a pasted file in chunks, up to 4 at once, each in a fresh plugin call. The
  chunks go into a staging file under `$TMPDIR/yazi-zipfs/writes/`, and the file is added to
  the archive once every byte has arrived.
- With `clipboard = true`, zipfs listens for Yazi's `@yank` event (so it doesn't matter
  which key or plugin yanked). It extracts the yanked entries, then builds the clipboard
  copy in `$TMPDIR/yazi-zipfs/<a>-clip/` from the listing, as clones (macOS) or hard links
  of the extracted files: the tree itself can still hold entries deleted from the archive.
  The paths go on the clipboard as file URLs, the format Finder's own Copy uses. The `<a>-`
  prefix means locking an encrypted archive deletes them along with its other decrypted
  copies.

## Cache

- Old versions of an archive's cache are removed as soon as the archive changes.
- Entering an archive removes cache entries not used for 7 days.
- Edited copies are saved into their archive before either cleanup deletes them.
- Clipboard copies (`clipboard = true`) are replaced by the next yank's.
- `g z` (`plugin zipfs clean`) empties the whole cache, except archives open in a tab (Yazi
  doesn't re-detect file types after a clean, so their previews would break) and archives
  with files yanked out of them (a paste still reads those).

## Limits

- Without `legacy_encoding`, names in an older code page show garbled. With it, names from
  a different code page than the one set can decode into wrong names.
- Nested archives are not entered (a zip inside a zip opens with your opener instead).
- A file of your own named `._something` inside an archive is hidden like Finder metadata.
- Every VFS call re-reads the cached listing (Yazi gives each call a fresh Lua state), so
  very large archives (tens of thousands of entries) will feel slower.
- Solid 7z and rar archives decompress everything before a file to reach it, so previews
  in big solid archives are slow.
- Cancelling a compress, extract or save-as in Yazi's task list (`w`) doesn't stop it: Yazi
  26.9.1 doesn't tell plugins, so 7zz runs on and the result still appears. To stop one,
  quit Yazi: that stops 7zz and deletes the temporary file.

## Development

```sh
mise install         # Lua 5.4 (what Yazi embeds) and StyLua, pinned in mise.toml
lua tests/unit.lua   # listing parser, format table, archive names
stylua .             # format (stylua.toml: Yazi's settings, 2-space indent)
tests/e2e.sh         # a real Yazi in tmux, driven with `ya emit-to`
```

The end-to-end tests need `yazi`, `ya`, `7zz`, `tmux`, `zstd` and `fzf`, and run everything in a
temp folder: their own Yazi config, plugin cache and archives, plus stub `trash` and editor
commands. `tests/e2e.sh zip_` runs only the tests whose names start with `zip_`;
`E2E_KEEP=1` keeps the temp folder. CI runs both on Ubuntu and macOS with Yazi 26.9.1.

## See also

[zippity](https://github.com/hawkff/zippity) covers far more (dmg and disk images, nested
archives, split volumes, compression settings, Finder tags) with a Rust helper and
explicit edit sessions.
zipfs stays small: plain Lua, Yazi's own keys, and edits that apply at once.

## License

MIT
