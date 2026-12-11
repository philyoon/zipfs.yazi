--- Shared state in Yazi's main Lua state: passwords, and what the tabs show. Every
--- ya.sync lives here, because each file gets its own plugin state.

local SCHEME, DOMAIN = "archive", "zip"

-- Passwords live in the plugin's state in Yazi's main Lua state, which outlives the fresh
-- state each VFS call gets. They are never written to disk and go when Yazi quits.
local get_password = ya.sync(function(st, archive) return st.passwords and st.passwords[archive] end)

-- `legacy_encoding` from setup() in init.lua, or nil.
local get_legacy_encoding = ya.sync(function(st) return st.legacy_encoding end)

-- The archives open in some tab, as { [archive path] = true }.
local function open_archives()
  local open = {}
  for i = 1, #cx.tabs do
    local cwd = cx.tabs[i].current.cwd
    if cwd.spec.scheme == SCHEME and cwd.base then
      open[(tostring(cwd.base.path):gsub("/+$", ""))] = true
    end
  end
  return open
end

-- Archives still needed unlocked: open in some tab, or with files yanked out of them, as a
-- paste outside reads those through the password.
local function held_archives()
  local held = open_archives()
  for _, f in pairs(cx.yanked) do -- Files, not Urls
    if f.url.spec.scheme == SCHEME and f.url.base then
      held[(tostring(f.url.base.path):gsub("/+$", ""))] = true
    end
  end
  return held
end

-- One @yank handler for both jobs: locking archives nothing holds any more, and (with
-- `clipboard = true`) putting files yanked inside an archive on the system clipboard.
local function sub_yank(st)
  if st.yank_sub then
    return
  end
  st.yank_sub = true
  ps.sub("@yank", function()
    if st.lock_check then
      st.lock_check()
    end
    if st.clipboard and not cx.yanked.is_cut then
      for _, f in pairs(cx.yanked) do -- Files, not Urls
        if f.url.spec.scheme == SCHEME then
          return ya.emit("plugin", { "zipfs", "clip" })
        end
      end
    end
  end)
end

-- Options from setup(): `legacy_encoding` (a name for iconv, or nil) and `clipboard`.
local set_options = ya.sync(function(st, legacy_encoding, clipboard)
  st.legacy_encoding = legacy_encoding
  st.clipboard = clipboard
  if clipboard then
    sub_yank(st)
  end
end)

-- The yanked files inside archives, as URL strings, or nil after a cut (`yank --cut` moves;
-- a copy on the clipboard would not).
local yanked_in_archives = ya.sync(function()
  if cx.yanked.is_cut then
    return nil
  end
  local out = {}
  for _, f in pairs(cx.yanked) do -- Files, not Urls
    if f.url.spec.scheme == SCHEME then
      out[#out + 1] = tostring(f.url)
    end
  end
  return out
end)

local set_password = ya.sync(function(st, archive, pw)
  st.passwords = st.passwords or {}
  st.passwords[archive] = pw
  st.locking = st.locking or {}
  st.locking[archive] = nil
  if pw and not st.watching then
    -- Once no tab is inside an archive with a password and nothing yanked comes from it,
    -- lock it: `plugin zipfs lock` saves edits, deletes the decrypted copies and forgets
    -- the password. That is too slow for this callback, so it runs as a plugin call of its
    -- own.
    st.watching = true
    function st.lock_check()
      local held = held_archives()
      for a in pairs(st.passwords) do
        if not held[a] and not st.locking[a] then
          st.locking[a] = true
          ya.emit("plugin", { "zipfs", "lock " .. ya.quote(a) })
        end
      end
    end
    ps.sub("cd", st.lock_check)
    sub_yank(st)
    -- A quit key (`q`, `Q`, or Ctrl+C on the last tab) would leave the decrypted copies
    -- behind, so cancel it (return nil) and run `plugin zipfs quit`, which locks first.
    -- That one's own quit is no key press, so it isn't caught here again. Ctrl+C runs
    -- `close`, whose quit on the last tab doesn't fire `key-quit` (Yazi 26.9.1).
    local function on_quit(body)
      if not next(st.passwords) then
        return body
      end
      ya.emit("plugin", { "zipfs", body.no_cwd_file and "quit --no-cwd-file" or "quit" })
    end
    ps.sub("key-quit", on_quit)
    ps.sub("key-close", function(body) return #cx.tabs > 1 and body or on_quit(body) end)
  end
end)

local unlocked = ya.sync(function(st)
  local out = {}
  for a in pairs(st.passwords or {}) do
    out[#out + 1] = a
  end
  return out
end)

local is_open = ya.sync(function(_, archive) return held_archives()[archive] == true end)

-- Forget every password except those of archives still in use (see held_archives).
-- Returns those archives, as a list.
local forget_passwords = ya.sync(function(st)
  local held, kept, out = held_archives(), {}, {}
  for a in pairs(held) do
    out[#out + 1] = a
    kept[a] = st.passwords and st.passwords[a]
  end
  st.passwords = kept
  return out
end)

local hovered = ya.sync(function()
  local f = cx.active.current.hovered
  return f
    and {
      url = tostring(f.url),
      is_regular = f.url.spec.is_regular,
      in_zip = f.url.spec.scheme == SCHEME,
      is_dir = f.cha.is_dir,
    }
end)

-- The archive the active tab is inside, if any.
local current_archive = ya.sync(function()
  local cwd = cx.active.current.cwd
  if cwd.spec.scheme == SCHEME and cwd.base then
    return (tostring(cwd.base.path):gsub("/+$", ""))
  end
end)

local cwd_url = ya.sync(function() return tostring(cx.active.current.cwd) end)

-- Whether the folder you are in lists `path` yet (Yazi's watcher adds new files a moment
-- after they appear).
local listed = ya.sync(function(_, path)
  for _, f in ipairs(cx.active.current.files) do
    if tostring(f.url) == path then
      return true
    end
  end
  return false
end)

-- Where you are: the folder and the hovered file, as one string to compare.
local place = ya.sync(function()
  local cur = cx.active.current
  return tostring(cur.cwd) .. "\n" .. (cur.hovered and tostring(cur.hovered.url) or "")
end)

-- What `compress` and `extract` act on: the selected files, or else the hovered one. Paths
-- are nil for anything that isn't a plain local file (inside an archive, say). `ignored` counts
-- yanked files when the hovered one was taken, so compress can say they are not used.
local targets = ya.sync(function()
  local tab = cx.active
  local function plain(url) return url.spec.is_regular and tostring(url) or nil end
  local paths, n = {}, 0
  for _, f in pairs(tab.selected) do -- Files, not Urls
    n = n + 1
    paths[n] = plain(f.url) or false
  end
  local ignored = 0
  if n == 0 and tab.current.hovered then
    n, paths[1] = 1, plain(tab.current.hovered.url) or false
    ignored = #cx.yanked
  end
  return { cwd = plain(tab.current.cwd), name = tab.current.cwd.name, paths = paths, ignored = ignored }
end)

return {
  SCHEME = SCHEME,
  DOMAIN = DOMAIN,
  get_password = get_password,
  get_legacy_encoding = get_legacy_encoding,
  set_options = set_options,
  yanked_in_archives = yanked_in_archives,
  open_archives = open_archives,
  set_password = set_password,
  unlocked = unlocked,
  is_open = is_open,
  forget_passwords = forget_passwords,
  hovered = hovered,
  current_archive = current_archive,
  cwd_url = cwd_url,
  place = place,
  listed = listed,
  targets = targets,
}
