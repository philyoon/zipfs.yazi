--- `plugin zipfs compress`, `extract`, `save-as` and `find`: make, unpack, convert and
--- search archives. zip and 7z are made with 7zz, tars with the system `tar` (7zz can't
--- write zstd, and tar picks the compression from the name). Loaded only by these commands.

local state = require(".state")
local SCHEME, DOMAIN, targets, get_password, set_password, current_archive, place, listed =
  state.SCHEME,
  state.DOMAIN,
  state.targets,
  state.get_password,
  state.set_password,
  state.current_archive,
  state.place,
  state.listed
local core = require(".core")
local FORMATS, format_of, exec, err, source, index, collect, with_progress =
  core.FORMATS, core.format_of, core.exec, core.err, core.source, core.index, core.collect, core.with_progress

-- Yazi shows three messages at a time and queues the rest, so each command shows one, and
-- success is brief.
local function notify(content, level)
  local timeout = ({ error = 8, warn = 5 })[level] or 2
  ya.notify { title = "zipfs", content = content, level = level or "info", timeout = timeout }
end

-- A job in Yazi's task list (`w`) for one long run, with a progress bar when `measured`.
-- Returns `at(percent)` and `done(err)`. Cancelling it there doesn't stop the run: Yazi
-- 26.9.1 doesn't tell the plugin.
local function new_task(title, measured)
  local task = ya.task("custom", { pool = "plugin", track = true, progress = measured }):name(title):spawn()
  if measured then
    task:progress { total = 1, workload = 100 }
  end
  task:acquire()
  local last = 0
  local function at(p)
    p = math.min(math.floor(p), 100)
    if measured and p > last then
      task:progress { processed = p - last }
      last = p
    end
  end
  local function done(e)
    if e then
      task:progress { failed = 1 }
      task:fail(tostring(e))
    else
      task:progress { success = 1 }
      task:succeed()
    end
  end
  return at, done
end

local function base(path) return path:match("[^/]+$") end
local function dir(path) return path:match("^(.*)/[^/]+$") or "." end

-- The folder an archive's entries are stored relative to, as Yazi's own compress does: the
-- nearest folder holding `here` (the folder you are in, or nil) and every one of `paths`.
-- Files picked in two folders keep those folders' names, so two "n.txt" never clash. ""
-- is the filesystem root.
local function shared_root(here, paths)
  local root = here or dir(paths[1])
  local function holds(p)
    local d = dir(p)
    return root == "" or d == root or d:sub(1, #root + 1) == root .. "/"
  end
  for _, p in ipairs(paths) do
    while not holds(p) do
      root = dir(root)
    end
  end
  return root
end

-- Go to `path`, what a run made, if you are still where `before` (from place()) says: the
-- folder it is in, on the same file. A run can take minutes, and moving the cursor after
-- you moved on could make your next key act on the wrong file.
--
-- It waits (up to 3 s) until the folder lists `path`: revealing a file Yazi hasn't seen yet
-- adds a placeholder (0B, -?????????) at the bottom, so the cursor would jump down and
-- back once the watcher brings in the real entry.
local function reveal_if_still(before, path)
  if not path or before:match("^[^\n]*") ~= dir(path) then
    return
  end
  for _ = 1, 60 do
    if listed(path) then
      break
    end
    ya.sleep(0.05)
  end
  if place() == before then
    ya.emit("reveal", { Url(path) })
  end
end

-- `name` without its archive extension: "a.tar.gz" -> "a", "a.zip" -> "a", "a.b" -> "a".
local function stem(name)
  local lower = name:lower()
  for _, f in ipairs(FORMATS) do
    local s = lower:find(f[1])
    if s and s > 1 then
      return name:sub(1, s - 1)
    end
  end
  return name:match("^(.+)%.[^.]+$") or name
end

local function exists(path) return fs.cha(Url(path)) ~= nil end

-- Archive name `name` numbered the way Yazi numbers a pasted name that is taken ("a_2.zip"),
-- but before the whole extension: ("a.tar.gz", 2) -> "a_2.tar.gz". tar picks the
-- compression from the end of the name, so Yazi's "a.tar_2.gz" would not do.
local function numbered(name, n)
  local s = stem(name)
  return string.format("%s_%d%s", s, n, name:sub(#s + 1))
end

-- Delete `path` (a temporary file or folder) if Yazi quits before the run is done. Quitting
-- kills 7zz or tar but never resumes this plugin, so its own cleanup doesn't run. A
-- detached shell waits on a pipe from Yazi; the pipe closes when Yazi exits, however it
-- exits, and when the returned handle is garbage collected. Keep the handle in a local
-- until the temp is renamed away or removed. A line written to it makes the shell exit
-- without deleting: build_into does that, since its "x.zip.zipfs.tmp" can be the next run's
-- name by the time a late garbage collection closes the pipe. Extract's folder names are
-- random, so there the late rm finds nothing.
-- (fd 3: a background job of a non-interactive sh gets /dev/null as stdin.)
local function remove_on_exit(path)
  local script = [[exec 3<&0
(trap 'rm -rf -- "$0"; exit' HUP TERM
if read -r _ <&3; then exit; fi
rm -rf -- "$0") >/dev/null 2>&1 &]]
  return Command("sh"):arg({ "-c", script, path }):stdin(Command.PIPED):stdout(Command.NULL):stderr(Command.NULL):spawn()
end

-- A name in `folder` that is free: `name`, else "name_1", "name_2", ... as Yazi's paste
-- numbers them, with the extension kept at the end for files.
local function free_name(folder, name, is_dir)
  if not exists(folder .. "/" .. name) then
    return name
  end
  local s, ext = name, ""
  if not is_dir then
    s, ext = name:match("^(.+)(%..+)$")
    s, ext = s or name, s and ext or ""
  end
  for i = 1, 999 do
    local candidate = string.format("%s_%d%s", s, i, ext)
    if not exists(folder .. "/" .. candidate) then
      return candidate
    end
  end
end

-- Run a command, writing `pw` to its stdin when given; `on_percent` as in core.collect.
-- Returns nil or an error.
-- 7zz args are passed with -spd, so "w*.txt" or an archive named "z*.zip" is that one name
-- and not a wildcard that also matches "w1.txt" or "z1.zip". -spd makes excludes literal
-- too, so ._ files are left out by their exact paths, from a list file: returns the arg and
-- the file to remove after the run, or nil when there is nothing to leave out.
local function exclude_list(paths)
  local names = {}
  for _, p in ipairs(paths) do
    if not p:find("\n", 1, true) then -- the list is one path per line
      names[#names + 1] = p
    end
  end
  if #names == 0 then
    return nil
  end
  local file = os.tmpname()
  local f = io.open(file, "wb")
  if not f then
    return nil
  end
  f:write(table.concat(names, "\n"), "\n")
  f:close()
  return "-x@" .. file, file
end

-- The ._ files under `rel` (paths relative to `root`), as paths relative to `root`.
local function dot_underscores(root, rel)
  local starts = {}
  for i, r in ipairs(rel) do
    starts[i] = "./" .. r -- a name starting with "-" would read as a find option
  end
  local out = Command("find")
    :cwd(root)
    :arg(starts)
    :arg({ "-name", "._*", "-print0" })
    :stdout(Command.PIPED)
    :stderr(Command.NULL)
    :output()
  local found = {}
  for p in ((out and out.stdout) or ""):gmatch("([^\0]+)\0") do
    found[#found + 1] = p:sub(3)
  end
  return found
end

local function spawn(cmd, pw, on_percent)
  local out, e = collect(cmd:stdout(Command.PIPED):stderr(Command.PIPED), pw, on_percent)
  if not out then
    return err("NotFound", "%s", e)
  elseif not out.status.success then
    return err("Other", "%s", (out.stderr ~= "" and out.stderr or out.stdout):gsub("%s+$", ""))
  end
end

local TARS =
  { "%.tar$", "%.tar%.gz$", "%.tgz$", "%.tar%.bz2$", "%.tbz2?$", "%.tar%.xz$", "%.txz$", "%.tar%.zst$", "%.tzst$" }

-- "zip", "7z", "tar" (any tar, compressed or not), or nil.
local function kind_of(name)
  local lower = name:lower()
  for _, p in ipairs(TARS) do
    if lower:find(p) then
      return "tar"
    end
  end
  local f = format_of(lower)
  return f and f.type
end

-- A file compressed on its own, not a tar: "notes.txt.gz". 7zz unpacks these to the one
-- file inside. (Compressed tars match FORMATS first.)
local SINGLES = { "%.gz$", "%.bz2$", "%.xz$", "%.zst$", "%.lzma$", "%.z$" }

local function is_single(name)
  local lower = name:lower()
  if format_of(lower) then
    return false
  end
  for _, p in ipairs(SINGLES) do
    if lower:find(p) then
      return true
    end
  end
  return false
end

-- Finder litter left out of the folders you compress. A file with one of these names that
-- you selected yourself still goes in, so its pattern is dropped then.
local JUNK = { ".DS_Store", "._*", "Icon\r" }

local function junk_excludes(paths)
  local out = {}
  for _, pat in ipairs(JUNK) do
    local picked = false
    for _, p in ipairs(paths) do
      local b = base(p)
      picked = picked or b == pat or (pat == "._*" and b:sub(1, 2) == "._")
    end
    if not picked then
      out[#out + 1] = pat
    end
  end
  return out
end

-- tar's compression flag for archive name `name`, or nil for a plain tar.
local function tar_flag(name)
  local lower = name:lower()
  for _, c in ipairs { { "gz", "-z" }, { "bz2?", "-j" }, { "xz", "-J" }, { "zst", "--zstd" } } do
    if lower:find("%.tar%." .. c[1] .. "$") or lower:find("%.t" .. c[1] .. "$") then
      return c[2]
    end
  end
end

-- Pack `paths` into `out` (a temporary name; the caller renames it into place to `name`),
-- stored relative to shared_root(here, paths). `pw` encrypts a zip (AES-256) or 7z (names
-- too). Returns nil or an error.
local function build(kind, out, name, paths, here, pw, excludes, on_percent)
  local root = shared_root(here, paths)
  local rel = {}
  for i, p in ipairs(paths) do
    rel[i] = p:sub(#root + 2)
  end
  root = root == "" and "/" or root
  if kind == "tar" then
    -- The flag comes from the final name: tar -a would read it from out's ".tmp".
    local cmd = Command("tar"):arg({ "-cf", out }):env("COPYFILE_DISABLE", "1") -- no ._ files on macOS
    if tar_flag(name) then
      cmd:arg(tar_flag(name))
    end
    for _, x in ipairs(excludes) do
      cmd:arg { "--exclude", x } -- GNU tar wants these before the files
    end
    cmd:arg({ "-C", root }):arg(rel)
    return spawn(cmd)
  end
  local args = { "a", "-t" .. kind, "-spd", "-sccUTF-8" }
  if pw then
    args[#args + 1] = "-p"
    args[#args + 1] = kind == "zip" and "-mem=AES256" or "-mhe=on"
  end
  local list
  for _, x in ipairs(excludes) do
    if x == "._*" then
      args[#args + 1], list = exclude_list(dot_underscores(root, rel))
    else
      args[#args + 1] = "-xr!" .. x -- an exact name
    end
  end
  args[#args + 1] = out
  args[#args + 1] = "--"
  table.move(rel, 1, #rel, #args + 1, args)
  if on_percent then
    args = with_progress(args)
  end
  local e = spawn(Command("7zz"):cwd(root):arg(args), pw, on_percent)
  if list then
    os.remove(list)
  end
  return e
end

-- Build beside `out` and rename over it: 7zz would add to an existing archive instead of
-- replacing it, and a failed run leaves nothing half-written. The temp is a visible
-- "out.zipfs.tmp", so you can see it grow and tell who is writing it. One already there
-- (another run, or a leftover) is never reused, as 7zz would add to it: a free
-- "out_1.zipfs.tmp" is taken instead.
local function build_into(kind, out, paths, here, pw, excludes, on_percent)
  local tmp
  for i = 0, 999 do
    tmp = string.format("%s%s.zipfs.tmp", out, i > 0 and "_" .. i or "")
    if not exists(tmp) then
      break
    end
  end
  local guard = remove_on_exit(tmp)
  local e = build(kind, tmp, base(out), paths, here, pw, excludes, on_percent)
  if not e then
    local ok, why = os.rename(tmp, out)
    e = not ok and err("Other", "%s", why) or nil
  end
  if e then
    os.remove(tmp)
  end
  if guard then
    guard:write_all("done\n") -- tmp is gone: the guard must not delete a later run's tmp
    guard:flush()
  end
  return e
end

local function confirm(question)
  local answer, event = ya.input { title = question .. " (y/N)", pos = { "top-center", y = 3, w = 50 } }
  return event == 1 and answer:lower() == "y"
end

-- Ask for a new password, twice. With `optional`, an empty one means none (returns "").
local function ask_new_password(verb, optional)
  local pw, event = ya.input {
    title = "Password for the new archive" .. (optional and " (empty for none):" or ":"),
    obscure = true,
    pos = { "top-center", y = 3, w = 50 },
  }
  if event ~= 1 then
    return nil
  elseif pw == "" then
    if optional then
      return ""
    end
    return nil, "Not " .. verb .. ": the password is empty"
  end
  local again
  again, event = ya.input { title = "Password again:", obscure = true, pos = { "top-center", y = 3, w = 50 } }
  if event ~= 1 then
    return nil
  elseif again ~= pw then
    return nil, "Not " .. verb .. ": the passwords differ"
  end
  return pw
end

-- `plugin zipfs compress [ext] [--encrypt]`: pack the selected files (or the hovered one)
-- into a new archive in the current folder. The name you type picks the format.
local function compress(job)
  ya.emit("escape", { visual = true })
  local t = targets()
  if not t.cwd or #t.paths == 0 then
    return notify("Compress works on files in a plain folder, not inside an archive", "warn")
  end
  for _, p in ipairs(t.paths) do
    if not p then
      return notify("Compress works on files in a plain folder, not inside an archive", "warn")
    end
  end

  -- A name that is taken gets a number, so Enter never replaces an archive.
  local first = (#t.paths == 1 and base(t.paths[1]) or t.name) .. "." .. (job.args[2] or "zip")
  local default, n = first, 0
  while exists(t.cwd .. "/" .. default) and n < 999 do
    n = n + 1
    default = numbered(first, n)
  end
  -- `y` clears the selection, so yank-then-compress packs only the hovered file: say so.
  local title = t.ignored > 0 and "Create archive (hovered only, yank not used):" or "Create archive:"
  local name, event = ya.input { title = title, value = default, pos = { "top-center", y = 3, w = 50 } }
  if event ~= 1 or name == "" then
    return
  end
  local out = name:sub(1, 1) == "/" and name or t.cwd .. "/" .. name
  local kind = kind_of(base(out))
  if not kind then
    return notify("Not created: end the name in .zip, .7z, .tar, .tar.gz, .tar.bz2, .tar.xz or .tar.zst", "warn")
  end

  local pw
  if job.args.encrypt then
    if kind == "tar" then
      return notify("Not created: only zip and 7z can be encrypted", "warn")
    end
    local why
    pw, why = ask_new_password("created")
    if not pw then
      return why and notify(why, "warn")
    end
  end

  if exists(out) and not confirm("Overwrite " .. base(out) .. "?") then
    return
  end
  -- The selection is used up: kept, `d` on the new archive would delete what went into it.
  ya.emit("escape", { select = true })
  local before = place()
  local at, done = new_task("Compress " .. base(out), kind ~= "tar") -- tar runs show no progress
  local e = build_into(kind, out, t.paths, t.cwd, pw, junk_excludes(t.paths), at)
  done(e)
  if e then
    return notify("Could not create " .. base(out) .. ": " .. tostring(e), "error")
  end
  notify("Created " .. base(out))
  reveal_if_still(before, out)
end

-- Extract all of `archive` into a new temporary folder beside `near`. `meta` keeps Finder
-- metadata (__MACOSX/, ._name), which is otherwise left out as it is hidden when browsing.
-- Returns the folder, its items and a remove_on_exit handle to hold while the folder is
-- in use, or nil and an error.
local function unpack_to(archive, near, meta, on_percent)
  local src, e = source(archive) -- a compressed tar is decompressed into the cache first
  if not src then
    return nil, e
  end
  local tmp = string.format("%s/.zipfs-extract-%d%d", dir(near), os.time(), math.random(1e6))
  local guard = remove_on_exit(tmp)
  local args, list = { "x", "-y", "-spd", "-sccUTF-8", "-o" .. tmp }, nil
  if not meta then
    local idx, ie = index(archive)
    if not idx then
      return nil, ie
    end
    local dots = {}
    for path, raw in pairs(idx.hidden) do
      if path:sub(1, 9) ~= "__MACOSX/" and path ~= "__MACOSX" then
        dots[#dots + 1] = raw
      end
    end
    args[#args + 1] = "-xr!__MACOSX"
    args[#args + 1], list = exclude_list(dots)
  end
  args[#args + 1] = src
  local _
  _, e = exec(args, archive, nil, on_percent)
  if list then
    os.remove(list)
  end
  if e then
    fs.remove("dir_all", Url(tmp))
    return nil, e
  end
  return tmp, fs.read_dir(Url(tmp), { resolve = true }) or {}, guard
end

-- Unpack `archive` next to itself. An archive with one top-level item yields just that
-- item, one with more gets a folder named after it. Returns the message, its level and
-- the path of what it made.
local function unpack(archive)
  local at, done = new_task("Extract " .. base(archive), true)
  local tmp, items, guard = unpack_to(archive, archive, false, at) -- guard: held until tmp is gone
  done(not tmp and items or nil)
  if not tmp then
    return "Could not extract " .. base(archive) .. ": " .. tostring(items), "error"
  end
  local folder, result = dir(archive), nil
  if #items == 0 then
    fs.remove("dir", Url(tmp))
    return base(archive) .. " is empty", "warn"
  elseif #items == 1 then
    result = free_name(folder, items[1].name, items[1].cha.is_dir)
    os.rename(tostring(items[1].url), folder .. "/" .. result)
    fs.remove("dir", Url(tmp))
  else
    result = free_name(folder, stem(base(archive)), true)
    os.rename(tmp, folder .. "/" .. result)
  end
  return "Extracted " .. base(archive) .. " to " .. result, nil, folder .. "/" .. result
end

-- Yazi picks "Extract here" from a file's content (`file --mime-type`), zipfs from its name.
-- So the opener can send files zipfs doesn't unpack: a pptx or docx is a zip inside, and a
-- cloud file read while it is still syncing in looks like one. Those go to the `open`
-- opener, as they would without the archive rule. Returns false when there is none.
local open_instead = ya.sync(function()
  local rules = rt.opener.open
  local matched, r = rules and rules:match(), nil
  if not matched then
    return false
  elseif rawget(_G, "Stat") then -- after Yazi 26.9.1 the matcher is called for each rule
    r = matched()
  else
    for _, rule in pairs(matched) do
      r = rule
      break
    end
  end
  if not r then
    return false
  end
  ya.emit("shell", { r.run, block = r.block, orphan = r.orphan })
  return true
end)

-- `plugin zipfs extract`: unpack the selected archives (or the hovered one) next to them,
-- and files compressed on their own (.gz, .xz, ...). `cmds` brings the password prompt and
-- the lock from cmds.lua.
local function extract(_, cmds)
  ya.emit("escape", { visual = true })
  local paths = targets().paths
  local none = #paths > 0 -- no archive among them, and none inside one
  for _, p in ipairs(paths) do
    none = none and p and not is_single(p) and not format_of(p)
  end
  if none and open_instead() then
    return
  end
  ya.emit("escape", { select = true }) -- used up, as in compress
  local before, made = place(), nil
  local lines, worst, skipped = {}, nil, 0
  local function report(msg, level, path)
    lines[#lines + 1] = msg
    made = path or made
    if level == "error" or (level == "warn" and worst ~= "error") then
      worst = level
    end
  end
  for _, p in ipairs(paths) do
    if p and is_single(p) then
      report(unpack(p))
    elseif not (p and format_of(p)) then
      skipped = skipped + 1
    elseif not cmds.needs_password(p) then
      report(unpack(p))
    else
      local ok, cancelled = cmds.ask_password(p)
      if ok then
        report(unpack(p))
        cmds.lock(p) -- asked only for this: don't keep the password or a decrypted listing
      elseif cancelled then
        report("Not extracted: " .. base(p) .. " needs the password", "warn")
      end
    end
  end
  if skipped > 0 then
    report(
      string.format("Skipped %d item%s: not an archive, or inside one", skipped, skipped > 1 and "s" or ""),
      "warn"
    )
  end
  if #lines > 0 then
    notify(table.concat(lines, "\n"), worst)
  end
  reveal_if_still(before, made) -- the last one made
end

-- `plugin zipfs save-as`: write the hovered archive, or the one you are in, into a new
-- one: another format, another password, or none. Everything goes along, Finder metadata
-- included. `cmds` brings the target, the password prompt and the lock from cmds.lua.
local function save_as(_, cmds)
  local archive = cmds.test_target()
  if not archive then
    return notify("Hover an archive or enter one first", "warn")
  end
  local asked = false -- unlocked only for this, so locked again at the end
  if cmds.needs_password(archive) then
    local ok, cancelled = cmds.ask_password(archive)
    if not ok then
      return cancelled and notify("Not saved: " .. base(archive) .. " needs the password", "warn")
    end
    asked = true
  end
  local function finish(msg, level)
    if asked then
      cmds.lock(archive)
    end
    if msg then
      notify(msg, level)
    end
  end

  local name = stem(base(archive))
  local default = name .. ".zip"
  if dir(archive) .. "/" .. default == archive then
    default = name .. "-copy.zip"
  end
  local input, event = ya.input { title = "Save as:", value = default, pos = { "top-center", y = 3, w = 50 } }
  if event ~= 1 or input == "" then
    return finish()
  end
  local out = input:sub(1, 1) == "/" and input or dir(archive) .. "/" .. input
  local kind = kind_of(base(out))
  if not kind then
    return finish("Not saved: end the name in .zip, .7z, .tar, .tar.gz, .tar.bz2, .tar.xz or .tar.zst", "warn")
  end

  local was_encrypted = get_password(archive) ~= nil
  local pw = ""
  if kind ~= "tar" then
    local why
    pw, why = ask_new_password("saved", true)
    if not pw then
      return finish(why, "warn")
    end
  end
  if pw == "" and was_encrypted and not confirm("Save without a password?") then
    return finish()
  end
  if exists(out) and not confirm("Overwrite " .. base(out) .. "?") then
    return finish()
  end

  -- Edits not yet saved into the archive go along.
  local idx = index(archive)
  if idx and core.writable(archive) then
    require(".edit").settle(archive, idx, nil)
  end
  -- Unpacking is the first half of the progress bar, packing the second.
  local before = place()
  local at, done = new_task("Save " .. base(out), true)
  local tmp, items, guard = unpack_to(archive, out, true, function(p) at(p / 2) end) -- guard: held until tmp is gone
  if not tmp then
    done(items)
    return finish("Could not save " .. base(out) .. ": " .. tostring(items), "error")
  elseif #items == 0 then
    done()
    fs.remove("dir", Url(tmp))
    return finish(base(archive) .. " is empty", "warn")
  end
  local paths = {}
  for i, it in ipairs(items) do
    paths[i] = tostring(it.url)
  end
  local e = build_into(kind, out, paths, nil, pw ~= "" and pw or nil, {}, function(p) at(50 + p / 2) end)
  done(e)
  fs.remove("dir_all", Url(tmp))
  if e then
    return finish("Could not save " .. base(out) .. ": " .. tostring(e), "error")
  end
  if out == archive and not asked then
    set_password(archive, pw ~= "" and pw or nil) -- you are inside: keep it browsable
  end
  finish(out == archive and "Saved " .. base(out) or "Saved " .. base(archive) .. " as " .. base(out))
  if out ~= archive then
    reveal_if_still(before, out)
  end
end

-- `plugin zipfs find`: pick any entry of the archive you are in with fzf, and go to it.
local function find()
  local archive = current_archive()
  if not archive then
    return notify("Enter an archive first", "warn")
  end
  local idx, e = index(archive)
  if not idx then
    return notify(tostring(e), "error")
  end
  local list = {}
  for path, info in pairs(idx.entries) do
    if path ~= "" then
      list[#list + 1] = info.dir and path .. "/" or path
    end
  end
  table.sort(list)

  local permit = ui.hide()
  local child, why =
    Command("fzf"):arg({ "--prompt", base(archive) .. "> " }):stdin(Command.PIPED):stdout(Command.PIPED):spawn()
  local out
  if child then
    child:write_all(table.concat(list, "\n") .. "\n")
    child:flush()
    out = child:wait_with_output()
  end
  permit:drop()
  if not child then
    return notify("find needs fzf in PATH: " .. tostring(why), "error")
  end
  local pick = out and out.stdout:gsub("%s+$", ""):gsub("/$", "")
  if not pick or pick == "" or not idx.entries[pick] then
    return -- cancelled
  end
  local url = Url(string.format("%s://%s/%s", SCHEME, DOMAIN, archive))
  for part in pick:gmatch("[^/]+") do
    url = url:join(part)
  end
  ya.emit("reveal", { url })
end

return {
  stem = stem,
  numbered = numbered,
  shared_root = shared_root,
  kind_of = kind_of,
  is_single = is_single,
  junk_excludes = junk_excludes,
  compress = compress,
  extract = extract,
  save_as = save_as,
  find = find,
}
