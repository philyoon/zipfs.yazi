--- `plugin zipfs clip`, run after a yank inside an archive when setup() has `clipboard = true`:
--- puts real copies of the yanked items on the system clipboard, so Finder and other apps can
--- paste them. Yazi's own paste doesn't need this; it reads through the archive.

local core = require(".core")
local state = require(".state")
local cache_root, archive_prefix, lookup, extract_many, AUTO_EXTRACT_MAX =
  core.cache_root, core.archive_prefix, core.lookup, core.extract_many, core.AUTO_EXTRACT_MAX

local function notify(content, level)
  ya.notify { title = "zipfs", content = content, level = level or "info", timeout = level and 8 or 3 }
end

-- The entries at or under `inner`, as inner paths: files, and folders (so empty ones are made).
local function walk(idx, inner, files, dirs)
  local info = idx.entries[inner]
  if not info.dir then
    files[#files + 1] = inner
    return
  end
  dirs[#dirs + 1] = inner
  for _, name in ipairs(idx.children[inner] or {}) do
    walk(idx, inner .. "/" .. name, files, dirs)
  end
end

-- Run a shell script with `input` on stdin. Returns an error message, or nil. Only the exit
-- status is waited for: wl-copy and xclip stay behind to serve the clipboard, holding any
-- output pipe open.
local function sh(script, input, ...)
  local child, e = Command("sh")
    :arg({ "-c", script, "sh", ... })
    :stdin(Command.PIPED)
    :stdout(Command.NULL)
    :stderr(Command.NULL)
    :spawn()
  if not child then
    return tostring(e)
  end
  child:write_all(input)
  child:flush()
  local status = child:wait()
  if not (status and status.success) then
    return string.format("%s exited with %s", script:match("exec (%S+)") or "sh", status and status.code or "?")
  end
end

local function newline_in(items)
  for _, it in ipairs(items) do
    for _, list in ipairs { it.files, it.dirs } do
      for _, p in ipairs(list) do
        if p:find("\n") then
          return true
        end
      end
    end
  end
  return false
end

-- A copy for the clipboard, apart from the cache tree: the tree can hold entries deleted from
-- the archive since, and edits write into it in place. A clone (macOS) or hard link costs no
-- space; a plain copy is the fallback.
local LINK = [[
while IFS= read -r src && IFS= read -r dst; do
  mkdir -p "${dst%/*}" && { cp -c "$src" "$dst" 2>/dev/null || ln "$src" "$dst" 2>/dev/null || cp "$src" "$dst"; } || exit 1
done
]]

-- The macOS pasteboard takes NSURLs; a plain JS array of them is refused, and reading back once
-- keeps every item after osascript exits (as ucp.yazi does it).
local MAC_COPY = [[
ObjC.import('AppKit');
function run() {
  var data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
  var text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding));
  var urls = $.NSMutableArray.array;
  text.split('\n').filter(function(s) { return s.length > 0; })
    .forEach(function(s) { urls.addObject($.NSURL.fileURLWithPath(s)); });
  var pb = $.NSPasteboard.generalPasteboard;
  pb.clearContents;
  if (!pb.writeObjects(urls)) throw new Error('Cannot write file URLs to the clipboard');
  pb.readObjectsForClassesOptions($.NSArray.arrayWithObject($.NSURL), $.NSDictionary.dictionary);
}
]]

local function file_url(path)
  return "file://" .. path:gsub("[^%w%-%._~/]", function(c) return string.format("%%%02X", c:byte()) end)
end

-- Returns an error message, or nil.
local function write_clipboard(paths)
  if ya.target_os() == "macos" then
    return sh('exec osascript -l JavaScript -e "$1"', table.concat(paths, "\n"), MAC_COPY)
  end
  local list = {}
  for i, p in ipairs(paths) do
    list[i] = file_url(p)
  end
  local uris = table.concat(list, "\r\n") .. "\r\n"
  if os.getenv("WAYLAND_DISPLAY") then
    return sh("exec wl-copy --type text/uri-list", uris)
  end
  return sh("exec xclip -selection clipboard -t text/uri-list", uris)
end

local function clip()
  local urls = state.yanked_in_archives()
  if not urls or #urls == 0 then
    return
  end

  local items, groups, total = {}, {}, 0
  for _, s in ipairs(urls) do
    local info, idx, archive, inner = lookup(Url(s))
    if not info then
      return notify("Not on the clipboard: " .. tostring(idx), "error")
    end
    local files, dirs = {}, {}
    walk(idx, inner, files, dirs)
    local g = groups[archive] or { idx = idx, inners = {} }
    groups[archive] = g
    for _, f in ipairs(files) do
      total = total + (idx.entries[f].len or 0)
      g.inners[#g.inners + 1] = f
    end
    items[#items + 1] = { archive = archive, idx = idx, inner = inner, files = files, dirs = dirs }
  end
  if total > AUTO_EXTRACT_MAX then
    return notify(
      string.format(
        "Not on the clipboard: %d MB is over %d MB. Yazi's paste still has them.",
        math.ceil(total / 1048576),
        AUTO_EXTRACT_MAX // 1048576
      ),
      "warn"
    )
  end
  if newline_in(items) then
    return notify("Not on the clipboard: a name has a line break in it", "warn")
  end

  for archive, g in pairs(groups) do
    local ok, e = extract_many(archive, g.idx, g.inners)
    if not ok then
      return notify("Not on the clipboard: " .. tostring(e), "error")
    end
  end

  -- One clipboard at a time: drop the copies made for the last one.
  for _, f in ipairs(fs.read_dir(Url(cache_root()), {}) or {}) do
    if (f.name or ""):find("^%x+%-clip$") then
      fs.remove("dir_all", f.url)
    end
  end

  local pairs_in, paths = {}, {}
  for i, it in ipairs(items) do
    -- Numbered folders keep two items of the same name (from different folders) apart.
    local base = string.format("%s/%sclip/%d", cache_root(), archive_prefix(it.archive), i)
    local cut = #it.inner - #it.inner:match("[^/]+$") -- leading folders of the yanked item
    for _, d in ipairs(it.dirs) do
      fs.create("dir_all", Url(base .. "/" .. d:sub(cut + 1)))
    end
    for _, f in ipairs(it.files) do
      pairs_in[#pairs_in + 1] = it.idx.tree .. "/" .. f
      pairs_in[#pairs_in + 1] = base .. "/" .. f:sub(cut + 1)
    end
    paths[i] = base .. "/" .. it.inner:sub(cut + 1)
  end
  local e = #pairs_in > 0 and sh(LINK, table.concat(pairs_in, "\n") .. "\n") or nil
  e = e or write_clipboard(paths)
  if e then
    return notify("Not on the clipboard: " .. e, "error")
  end
  notify(#paths == 1 and "Copied to the clipboard" or string.format("Copied %d items to the clipboard", #paths))
end

return { clip = clip, walk = walk, file_url = file_url }
