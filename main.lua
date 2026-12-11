--- Browse archives as folders through Yazi's custom VFS (kind = "mount"): zip and 7z
--- (read and write), rar, iso, cab and tar, plain or compressed (read-only).
---
--- Listing, extraction and edits go through `7zz`, which keeps non-ASCII names intact
--- (`zipinfo`/`unzip` on macOS turn them into "????").
---
--- Supported edits: trash, delete, rename, new folder, new file, paste into the archive. Each
--- one rewrites the whole archive (that is how zip and 7z work), so they are serialized per
--- archive with a lock.
---
--- Opened files are saved back too. The opener gets the extracted copy, and Yazi's own
--- `upload` (which syncs a cache copy back) only works for SFTP, so zipfs does it itself: a
--- copy newer than its entry has been edited, and the next time Yazi looks at its folder
--- (refresh, focus, cd) it is added back into the zip.
---
--- Entries are extracted into a cache folder and every File points its `backing` at the
--- extracted copy. Yazi 26.9.1 refuses to `download` from mount URLs ("Cannot download
--- non-remote file"), but `backing` is what previewers, `file --mime-type` and opener `%s`
--- read, so this is what makes preview and open work.

local core = require(".core")
local AUTO_EXTRACT_MAX, ENCRYPTED_FOLDER_MAX, writable, err, locate =
  core.AUTO_EXTRACT_MAX, core.ENCRYPTED_FOLDER_MAX, core.writable, core.err, core.locate
local index, lookup, make_file, extracted, extract_many =
  core.index, core.lookup, core.make_file, core.extracted, core.extract_many
local extract, secs = core.extract, core.secs
local edit = require(".edit")
local remove, rename, create_dir, settle, child_inners =
  edit.remove, edit.rename, edit.create_dir, edit.settle, edit.child_inners
local open_write, close_write, set_len, write_chunk, trash, WRITES =
  edit.open_write, edit.close_write, edit.set_len, edit.write_chunk, edit.trash, edit.WRITES

-- Yazi after 26.9.1 changed the provider protocol: `Stat` replaces `Cha`, ops are declared
-- with 0/1 capabilities, opens return a handle, and Read, Write and ReadDir are streamed.
local NEW = rawget(_G, "Stat") ~= nil

-- Declared ops are the only ones Yazi calls; the rest fall back to its own defaults.
local CAPABILITIES = {
  absolute = 1,
  canonicalize = 1,
  casefold = 1,
  create_dir = 1,
  create_file = 1,
  create_file_new = 1,
  file = 1,
  lstat = 1,
  open = 1,
  read_dir = 1,
  remove_dir = 1,
  remove_dir_all = 1,
  remove_file = 1,
  rename = 1,
  revalidate = 1,
  set_attrs = 1,
  stat = 1,
  trash = 1,
}

local READ_CHUNK = 256 * 1024

-- The handle a new-protocol open returns. zipfs keeps no per-handle state: writes are
-- staged on disk by path, because every call runs in a fresh Lua state.
local function handle(random) return { id = 0, random = random } end

-- Offsets and sizes come as numbers before Yazi 26.9.1's successor, as `Id` userdata after.
local function num(n)
  if type(n) == "userdata" then
    return n.value
  end
  return n
end

local M = {}

-- Options, from init.lua: require("zipfs"):setup { legacy_encoding = "CP949", clipboard = true }
function M:setup(opts)
  opts = opts or {}
  require(".state").set_options(opts.legacy_encoding, opts.clipboard == true)
end

function M:provide(job)
  local op = job.op

  local d = op == "Open" and job.demand
  if WRITES[op] or (d and (d.write or d.append or d.create or d.create_new or d.truncate)) then
    local archive = locate(job.url or job.from)
    if archive and not writable(archive) then
      local e = err("PermissionDenied", "%s is read-only: zipfs can only change zip and 7z", archive)
      local fails_with_nil = op == "Open" or op == "CreateFile" or op == "CreateFileNew" or (NEW and op == "Rename")
      return not fails_with_nil and false or nil, e
    end
  end

  if op == "Capabilities" then
    if NEW then
      return CAPABILITIES
    end
    return { symlink = false, hard_link = false, trash = true, copy_progressive = false }
  elseif op == "Absolute" or op == "Canonicalize" then
    return fs.clean_url(job.url)
  elseif op == "Casefold" then
    -- Must fail for a missing path: `a docs/new.txt` only creates `docs` when it does.
    local info, e = lookup(job.url)
    return info and job.url, e
  elseif op == "Metadata" or op == "SymlinkMetadata" or op == "Stat" or op == "Lstat" then
    local info, idx, _, inner = lookup(job.url)
    if not info then
      return nil, idx
    end
    local _, cha = make_file(job.url, idx, inner)
    return cha
  elseif op == "File" then
    local info, idx, archive, inner = lookup(job.url)
    if not info then
      return nil, idx
    end
    idx = settle(archive, idx, { inner })
    info = idx.entries[inner] or info
    -- After a paste Yazi refreshes the pasted file through here and previews it at once,
    -- before any ReadDir, so a copy extracted from the old entry is refreshed here too.
    local path = idx.tree .. "/" .. inner
    if not info.dir and fs.cha(Url(path)) and not extracted(path, info) then
      extract_many(archive, idx, { inner })
    end
    return (make_file(job.url, idx, inner))
  elseif op == "Revalidate" then
    -- Returning a File means "changed, reload it", nil means "unchanged". The first call
    -- carries a placeholder File, so this is also what triggers the first ReadDir.
    -- Yazi revalidates the folders on screen on refresh, focus and cd, which makes this the
    -- place where files edited through an opener get saved back.
    local url = job.file.url
    local info, idx, archive, inner = lookup(url)
    if not info then
      return nil, idx
    end
    local saved = false
    if info.dir then
      idx, saved = settle(archive, idx, child_inners(idx, inner))
    end
    local new, cha = make_file(url, idx, inner)
    local old = job.file.stat or job.file.cha -- `stat` after Yazi 26.9.1
    if
      saved
      or secs(old.mtime) ~= secs(cha.mtime)
      or secs(old.ctime) ~= secs(cha.ctime)
      or old.len ~= cha.len
      or old.mode ~= cha.mode
    then
      return new
    end
    return nil
  elseif op == "ReadDir" then
    local info, idx, archive, inner = lookup(job.url)
    if not info then
      return nil, idx
    elseif not info.dir then
      return nil, err("NotADirectory", "Not a directory: %s", inner)
    end
    idx = settle(archive, idx, child_inners(idx, inner))

    local list, stale, budget = {}, {}, ENCRYPTED_FOLDER_MAX
    for _, name in ipairs(idx.children[inner] or {}) do
      local child = inner == "" and name or inner .. "/" .. name
      local file, cha = make_file(job.url:join(name), idx, child)
      list[#list + 1] = { file = file, cha = cha }

      -- A copy extracted before the entry was replaced. Yazi won't run the fetcher again
      -- for a file it already knows, so refresh it here or the preview stays old.
      local info = idx.entries[child]
      local path = idx.tree .. "/" .. child
      if not info.dir and fs.cha(Url(path)) and not extracted(path, info) then
        stale[#stale + 1] = child
      elseif idx.gen and not info.dir and info.len <= math.min(budget, AUTO_EXTRACT_MAX) and not fs.cha(Url(path)) then
        -- An unlocked archive: its copies were deleted when it was last locked, and
        -- Yazi won't fetch files it has seen before, so extract the folder here.
        stale[#stale + 1], budget = child, budget - info.len
      end
    end
    if #stale > 0 then
      extract_many(archive, idx, stale)
    end
    if rawget(_G, "Stat") then -- after Yazi 26.9.1, entries are streamed as Files
      return ya.co(function()
        for _, e in ipairs(list) do
          coroutine.yield(e.file)
        end
      end)
    end
    return list
  elseif op == "CreateFile" or op == "CreateFileNew" then
    local new = op == "CreateFileNew"
    local ok, e = open_write(job.url, { write = true, create = not new, create_new = new, truncate = not new })
    return ok and handle("none"), e
  elseif op == "Open" then
    local d = job.demand
    if d.write or d.append or d.create or d.create_new or d.truncate then
      local ok, e = open_write(job.url, d)
      if NEW then
        return ok and handle("none"), e
      end
      return ok, e
    end
    -- Read: used when copying out of the archive (yank inside, paste outside).
    local path, e = extract(job.url)
    if NEW then
      return path and handle("read"), e
    end
    return path and 0, e
  elseif op == "Read" and NEW then
    -- Stream the extracted copy from the offset to the end.
    return ya.co(function()
      local path, e = extract(job.url)
      if not path then
        return nil, e
      end
      local f = io.open(path, "rb")
      if not f then
        return nil, err("NotFound", "Cache file vanished: %s", path)
      end
      f:seek("set", num(job.offset))
      while true do
        local bytes = f:read(READ_CHUNK)
        if not bytes then
          break
        end
        coroutine.yield(bytes)
      end
      f:close()
    end)
  elseif op == "Read" then
    local path, e = extract(job.url)
    if not path then
      return nil, e
    end
    local f = io.open(path, "rb")
    if not f then
      return nil, err("NotFound", "Cache file vanished: %s", path)
    end
    f:seek("set", job.offset)
    local bytes = f:read(job.len) or ""
    f:close()
    return bytes
  elseif op == "RemoveFile" then
    return remove(job.url, "file")
  elseif op == "RemoveDir" then
    return remove(job.url, "dir")
  elseif op == "RemoveDirAll" then
    if NEW then -- streamed: nothing to report until it is done
      return ya.co(function()
        local ok, e = remove(job.url, "all")
        if not ok then
          return nil, e
        end
      end)
    end
    return remove(job.url, "all")
  elseif op == "Rename" then
    local ok, e = rename(job.from, job.to, NEW)
    if NEW then -- the new protocol returns the renamed Url
      return ok and job.to or nil, e
    end
    return ok, e
  elseif op == "CreateDir" then
    return create_dir(job.url)
  elseif op == "Trash" then
    return trash(job.url)
  elseif op == "SetLen" then
    return set_len(job.url, num(job.size))
  elseif op == "Write" and NEW then
    -- Chunks arrive in order; acknowledge each with the offset it ends at. The stream ends
    -- when Yazi shuts the file down, which is the point to update the archive: Close comes
    -- later, from the handle's drop, after Yazi may already have renamed the file.
    return ya.co(function()
      for chunk in job.stream do
        local ok, e = write_chunk(job.url, num(chunk.from), chunk.bytes)
        if not ok then
          return nil, e
        end
        coroutine.yield(chunk.to)
      end
      local ok, e = close_write(job.url)
      if not ok then
        return nil, e
      end
    end)
  elseif op == "Close" then
    return close_write(job.url) -- an empty file gets no Write at all
  elseif op == "Write" then
    return write_chunk(job.url, job.offset, job.bytes)
  elseif op == "SetAttrs" then
    return true -- zip keeps no attributes worth setting here; Yazi ignores the result anyway
  end

  return false, err("Unsupported", "zipfs does not support %s", op)
end

-- Fetcher for `archive://*`: extract the files Yazi is asking about, then let the stock
-- `mime.local` fetcher run `file` on the extracted copies (File.path is the backing path).
function M:fetch(job)
  local groups, big = {}, {}
  for _, file in ipairs(job.files) do
    local stat = file.stat or file.cha -- `stat` after Yazi 26.9.1
    if stat.len > AUTO_EXTRACT_MAX then
      big[#big + 1] = file
    elseif not stat.is_dir then
      local archive, inner = locate(file.url)
      if archive then
        groups[archive] = groups[archive] or {}
        table.insert(groups[archive], inner)
      end
    end
  end

  for archive, inners in pairs(groups) do
    local idx = index(archive)
    if idx then
      local ok, e = extract_many(archive, idx, inners)
      if not ok then
        ya.err("zipfs: " .. tostring(e))
      end
    end
  end

  local rest = {}
  for _, file in ipairs(job.files) do
    if (file.stat or file.cha).len <= AUTO_EXTRACT_MAX then
      rest[#rest + 1] = file
    end
  end

  return ya.co(function()
    for _, file in ipairs(big) do
      coroutine.yield(file, { "application/octet-stream" })
    end
    if #rest > 0 then
      local next = require("mime.local"):fetch(ya.dict_merge(job, { files = rest }))
      local file, result = next()
      while file do
        file, result = next(coroutine.yield(file, result))
      end
    end
  end)
end

function M:entry(job) return require(".cmds").entry(job) end

return M
