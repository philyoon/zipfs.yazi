-- Unit tests for the pure parts of core.lua (listing parser, format table) and pack.lua.
-- Run from anywhere: lua tests/unit.lua   (Lua 5.4+, no other dependencies)
--
-- The plugin expects Yazi's globals. Only `ya.sync` runs at load time, so that is all the
-- stub needs; everything else is touched only inside functions these tests don't call.
-- Yazi resolves `require(".name")` to name.lua beside the plugin; so does this shim.

ya = { sync = function(f) return f end }

local here = arg[0]:match("^(.*)/[^/]+$") or "."
local plain_require, loaded = require, {}
function require(name)
  if name:sub(1, 1) ~= "." then
    return plain_require(name)
  end
  loaded[name] = loaded[name] or dofile(here .. "/../" .. name:sub(2) .. ".lua")
  return loaded[name]
end
local T = require(".core")

local failed, passed = 0, 0

local function check(name, cond, detail)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    print("FAIL " .. name .. (detail and (": " .. detail) or ""))
  end
end

local function eq(name, got, want)
  check(name, got == want, string.format("got %s, want %s", tostring(got), tostring(want)))
end

local function sorted(t)
  local out = {}
  for _, v in ipairs(t or {}) do
    out[#out + 1] = v
  end
  table.sort(out)
  return table.concat(out, ",")
end

-- Build `7zz l -slt -ba` style output from a list of field tables.
local function listing(blocks)
  local out = {}
  for _, b in ipairs(blocks) do
    local lines = {}
    for _, k in ipairs { "ZipfsLocked", "Path", "Folder", "Size", "Modified", "Attributes", "Encrypted", "Method" } do
      if b[k] then
        lines[#lines + 1] = k .. " = " .. b[k]
      end
    end
    out[#out + 1] = table.concat(lines, "\n")
  end
  return table.concat(out, "\n\n") .. "\n"
end

-- format_of / writable ------------------------------------------------------------------

for name, want in pairs {
  ["a.zip"] = "zip",
  ["A.ZIP"] = "zip",
  ["lib.jar"] = "zip",
  ["b.7z"] = "7z",
  ["c.rar"] = "ro",
  ["d.tar"] = "ro",
  ["e.tar.gz"] = "tar",
  ["f.tgz"] = "tar",
  ["g.tar.bz2"] = "tar",
  ["h.tbz"] = "tar",
  ["i.tbz2"] = "tar",
  ["j.tar.xz"] = "tar",
  ["k.txz"] = "tar",
  ["l.tar.zst"] = "tar",
  ["m.tzst"] = "tar",
  ["book.epub"] = "zip",
  ["app.apk"] = "zip",
  ["pkg.whl"] = "zip",
  ["comic.cbz"] = "zip",
  ["comic.cb7"] = "7z",
  ["comic.cbr"] = "ro",
  ["disc.iso"] = "ro",
  ["setup.cab"] = "ro",
  ["image.dmg"] = nil, -- 7zz lists folders in it as files
  ["n.gz"] = nil, -- a plain gzip file is not an archive of files
  ["o.txt"] = nil,
  ["zip"] = nil,
} do
  local f = T.format_of("/x/" .. name)
  local got = f and (f.tar and "tar" or f.type or "ro") or nil
  eq("format_of " .. name, got, want)
end

-- 7zz -bsp1 progress: percentages between backspaces.
eq("percent: last one wins", T.percent("  0%\b\b\b\b    \b\b\b\b 10% + big\b\b 21% + big"), 21)
eq("percent: none", T.percent("  0M Scan\b\b\b"), nil)
eq("percent: 100", T.percent("100%"), 100)
local wp = T.with_progress { "x", "-y", "/a.zip" }
eq("with_progress keeps the command first", table.concat(wp, " "), "x -bsp1 -bso0 -y /a.zip")

check("zip is writable", T.writable("/x/a.zip"))
check("7z is writable", T.writable("/x/a.7z"))
check("rar is read-only", not T.writable("/x/a.rar"))
check("tar.gz is read-only", not T.writable("/x/a.tar.gz"))

-- parse_time / parse_mode ---------------------------------------------------------------

eq(
  "parse_time plain",
  T.parse_time("2026-01-02 03:04:05"),
  os.time { year = 2026, month = 1, day = 2, hour = 3, min = 4, sec = 5 }
)
eq("parse_time 7z fractions", T.parse_time("2026-01-02 03:04:05.1234567"), T.parse_time("2026-01-02 03:04:05"))
eq("parse_time empty", T.parse_time(""), nil)

eq("parse_mode zip file", T.parse_mode("-rw-r--r--", false), tonumber("100644", 8))
eq("parse_mode 7z dir", T.parse_mode("D drwxr-x---", true), tonumber("40750", 8))
eq("parse_mode exec", T.parse_mode("A -rwxr-xr-x", false), tonumber("100755", 8))
eq("parse_mode windows zip", T.parse_mode("A", false), tonumber("100644", 8))
eq("parse_mode windows dir", T.parse_mode("D", true), tonumber("40755", 8))

-- parse_listing: zip ----------------------------------------------------------------------

do
  local idx = T.parse_listing(listing {
    { Path = "docs", Folder = "+", Size = "0", Modified = "2026-01-01 00:00:00", Attributes = "D drwxr-xr-x" },
    { Path = "docs/a.txt", Folder = "-", Size = "12", Modified = "2026-01-01 00:00:02", Attributes = "-rw-r--r--" },
    { Path = "한글.txt", Folder = "-", Size = "3", Attributes = "-rw-r--r--" },
  })
  eq("zip root children", sorted(idx.children[""]), sorted { "docs", "한글.txt" })
  check("zip docs is dir", idx.entries.docs.dir)
  eq("zip file len", idx.entries["docs/a.txt"].len, 12)
  eq("zip korean len", idx.entries["한글.txt"].len, 3)
  eq("zip raw path kept", idx.entries["docs/a.txt"].raw, "docs/a.txt")
end

-- parse_listing: legacy (CP949) names, as 7zz escapes them --------------------------------

do
  -- "한글/문서.txt" in CP949 is C7 D1 B1 DB / B9 AE BC AD. 7zz shows bytes that aren't UTF-8
  -- as U+EF80 + byte; D1 B1 happen to be valid UTF-8 (U+0471) and pass through.
  local esc = function(b) return utf8.char(0xEF00 + b) end
  local dir = esc(0xC7) .. "ѱ" .. esc(0xDB)
  local raw = dir .. "/" .. esc(0xB9) .. esc(0xAE) .. esc(0xBC) .. esc(0xAD) .. ".txt"
  eq("legacy bytes, macOS escapes", T.legacy_bytes(raw), "\xC7\xD1\xB1\xDB/\xB9\xAE\xBC\xAD.txt")
  eq("legacy bytes, Linux raw", T.legacy_bytes("\xC7\xD1\xB1\xDB.txt"), "\xC7\xD1\xB1\xDB.txt")
  eq("legacy bytes, UTF-8", T.legacy_bytes("한글.txt"), nil)
  local idx = T.parse_listing(
    listing {
      { Path = raw, Folder = "-", Size = "2" },
    },
    { [raw] = "한글/문서.txt" }
  )
  eq("legacy root", sorted(idx.children[""]), "한글")
  eq("legacy raw kept", idx.entries["한글/문서.txt"].raw, raw)
  eq("legacy marked", idx.entries["한글/문서.txt"].legacy, true)
  eq("legacy implicit dir raw", idx.entries["한글"].raw, dir)
  eq("utf8 not legacy", T.parse_listing(listing { { Path = "a.txt", Size = "1" } }).entries["a.txt"].legacy, nil)
end

-- parse_listing: zip without directory entries (zip -D) ---------------------------------

do
  local idx = T.parse_listing(listing {
    { Path = "a/b/c.txt", Folder = "-", Size = "1" },
  })
  check("implicit dir a", idx.entries.a and idx.entries.a.dir)
  check("implicit dir a/b", idx.entries["a/b"] and idx.entries["a/b"].dir)
  eq("implicit children", sorted(idx.children["a/b"]), "c.txt")
  eq("implicit root", sorted(idx.children[""]), "a")
end

-- parse_listing: 7z (no Folder field; directories marked by "D" attributes) -------------

do
  local idx = T.parse_listing(listing {
    { Path = "d", Size = "0", Attributes = "D drwxr-xr-x" },
    { Path = "b.txt", Size = "7", Attributes = "A -rw-r--r--" },
    { Path = "d/a.txt", Size = "3", Attributes = "A -rw-r--r--" },
  })
  check("7z d is dir", idx.entries.d.dir)
  check("7z b.txt is file", not idx.entries["b.txt"].dir)
  eq("7z d children", sorted(idx.children.d), "a.txt")
end

-- parse_listing: tar with "./" paths --------------------------------------------------

do
  local idx = T.parse_listing(listing {
    { Path = ".", Folder = "+" },
    { Path = "./b.txt", Folder = "-", Size = "7" },
    { Path = "./d", Folder = "+" },
    { Path = "./d/a.txt", Folder = "-", Size = "3" },
  })
  eq("tar root children", sorted(idx.children[""]), sorted { "b.txt", "d" })
  check("tar no '.' entry", idx.entries["."] == nil)
  eq("tar raw keeps ./", idx.entries["d/a.txt"].raw, "./d/a.txt")
  eq("tar d children", sorted(idx.children.d), "a.txt")
end

-- parse_listing: hostile paths are dropped ---------------------------------------------

do
  local idx = T.parse_listing(listing {
    { Path = "../evil.txt", Folder = "-", Size = "1" },
    { Path = "ok/../../evil2.txt", Folder = "-", Size = "1" },
    { Path = "..", Folder = "+" },
    { Path = "/abs.txt", Folder = "-", Size = "1" },
    { Path = "fine.txt", Folder = "-", Size = "1" },
  })
  check("drops ../", idx.entries["../evil.txt"] == nil)
  check("drops a/../..", idx.entries["ok/../../evil2.txt"] == nil)
  check("drops ..", idx.entries[".."] == nil)
  check("absolute made relative", idx.entries["abs.txt"] ~= nil)
  check("keeps normal", idx.entries["fine.txt"] ~= nil)
end

-- parse_listing + companions: macOS metadata ------------------------------------------

do
  local idx = T.parse_listing(listing {
    { Path = "photo.txt", Folder = "-", Size = "6" },
    { Path = "._photo.txt", Folder = "-", Size = "4" },
    { Path = "d2", Folder = "+" },
    { Path = "d2/x.txt", Folder = "-", Size = "2" },
    { Path = "__MACOSX", Folder = "+" },
    { Path = "__MACOSX/._photo.txt", Folder = "-", Size = "4" },
    { Path = "__MACOSX/._d2", Folder = "-", Size = "4" },
    { Path = "__MACOSX/d2", Folder = "+" },
    { Path = "__MACOSX/d2/._x.txt", Folder = "-", Size = "4" },
  })
  eq("mac root children", sorted(idx.children[""]), sorted { "d2", "photo.txt" })
  check("no __MACOSX entry", idx.entries.__MACOSX == nil)
  check("no ._photo entry", idx.entries["._photo.txt"] == nil)
  check("__MACOSX remembered", idx.hidden["__MACOSX/d2/._x.txt"] ~= nil)

  local function names(list, i)
    local out = {}
    for _, c in ipairs(list) do
      out[#out + 1] = c[i]
    end
    return table.concat(out, ",")
  end
  local c = T.companions(idx, "photo.txt", "pic.txt")
  eq("file companions", names(c, 1), "._photo.txt,__MACOSX/._photo.txt")
  eq("file companions renamed", names(c, 2), "._pic.txt,__MACOSX/._pic.txt")
  c = T.companions(idx, "d2", "e")
  eq("folder companions (subtree once)", names(c, 1), "__MACOSX/._d2,__MACOSX/d2")
  eq("folder companions renamed", names(c, 2), "__MACOSX/._e,__MACOSX/e")
  eq("nested file companions", names(T.companions(idx, "d2/x.txt"), 1), "__MACOSX/d2/._x.txt")
  eq("none for unrelated", #T.companions(idx, "nothing"), 0)
end

-- parse_listing: encryption flags ------------------------------------------------------

do
  local idx = T.parse_listing(listing {
    { Path = "a.txt", Folder = "-", Size = "1", Encrypted = "+", Method = "AES-256 Deflate" },
    { Path = "b.txt", Folder = "-", Size = "1", Encrypted = "-", Method = "Deflate" },
  })
  check("zip encrypted", idx.encrypted)
  check("zip aes", idx.aes)
  check("zip names not locked", not idx.locked)
  check("entry encrypted", idx.entries["a.txt"].encrypted)
  check("entry plain", not idx.entries["b.txt"].encrypted)

  idx = T.parse_listing(listing {
    { Path = "a.txt", Folder = "-", Size = "1", Encrypted = "+", Method = "ZipCrypto Store" },
  })
  check("zipcrypto is not aes", idx.encrypted and not idx.aes)

  idx = T.parse_listing(listing {
    { ZipfsLocked = "+" },
    { Path = "a.txt", Size = "1", Attributes = "A -rw-r--r--", Encrypted = "+", Method = "LZMA2:12 7zAES:19" },
  })
  check("7z names locked", idx.locked)
  eq("locked marker adds no entry", sorted(idx.children[""]), "a.txt")

  idx = T.parse_listing(listing { { Path = "a.txt", Folder = "-", Size = "1" } })
  check("plain zip", not idx.encrypted and not idx.locked)
end

-- pack: names for compress and extract ---------------------------------------------------

do
  local P = require(".pack")
  for name, want in pairs {
    ["a.zip"] = "a",
    ["A.ZIP"] = "A",
    ["a.tar.gz"] = "a",
    ["a.b.tgz"] = "a.b",
    ["book.epub"] = "book",
    ["notes.txt"] = "notes",
    ["plain"] = "plain",
    [".zip"] = ".zip",
  } do
    eq("stem " .. name, P.stem(name), want)
  end
  for name, want in pairs {
    ["a.zip"] = "zip",
    ["a.7z"] = "7z",
    ["a.tar"] = "tar",
    ["a.TAR.ZST"] = "tar",
    ["a.tgz"] = "tar",
    ["a.txz"] = "tar",
    ["a.rar"] = nil, -- 7zz can't write rar
    ["a.txt"] = nil,
  } do
    eq("kind_of " .. name, P.kind_of(name), want)
  end
  for name, want in pairs {
    ["notes.txt.gz"] = true,
    ["dump.SQL.XZ"] = true,
    ["a.zst"] = true,
    ["old.Z"] = true,
    ["a.tar.gz"] = false, -- a compressed tar, extracted as an archive
    ["a.tgz"] = false,
    ["a.zip"] = false,
    ["a.zipx"] = false,
  } do
    eq("is_single " .. name, P.is_single(name), want)
  end
  eq("numbered zip", P.numbered("folder.zip", 1), "folder_1.zip")
  eq("numbered tar.gz", P.numbered("a.b.tar.gz", 2), "a.b_2.tar.gz")
  eq("root: picks here", P.shared_root("/w/in", { "/w/in/a", "/w/in/b" }), "/w/in")
  eq("root: picks below here", P.shared_root("/w", { "/w/in/a", "/w/src/b" }), "/w")
  eq("root: picks beside here", P.shared_root("/w/out", { "/w/src/b" }), "/w")
  eq("root: two folders, same name", P.shared_root("/w/out", { "/w/a/n", "/w/b/n" }), "/w")
  eq("root: prefix is not a parent", P.shared_root("/w/in", { "/w/inbox/a" }), "/w")
  eq("root: up to /", P.shared_root("/w", { "/x/a" }), "")
  eq("root: no here", P.shared_root(nil, { "/t/a", "/t/b" }), "/t")
  eq("junk all", table.concat(P.junk_excludes { "/a/folder" }, ","), ".DS_Store,._*,Icon\r")
  eq("junk picked", table.concat(P.junk_excludes { "/a/folder", "/a/.DS_Store", "/a/._x" }, ","), "Icon\r")
end

-- clip: what a yanked folder brings, and clipboard URLs ------------------------------------

do
  local C = require(".clip")
  local idx = T.parse_listing(listing {
    { Path = "d", Folder = "+" },
    { Path = "d/a.txt", Folder = "-", Size = "1" },
    { Path = "d/empty", Folder = "+" },
    { Path = "d/sub/b.txt", Folder = "-", Size = "2" },
    { Path = "other.txt", Folder = "-", Size = "3" },
  })
  local files, dirs = {}, {}
  C.walk(idx, "d", files, dirs)
  eq("walk files", sorted(files), "d/a.txt,d/sub/b.txt")
  eq("walk dirs", sorted(dirs), "d,d/empty,d/sub")
  files, dirs = {}, {}
  C.walk(idx, "other.txt", files, dirs)
  eq("walk one file", table.concat(files, ",") .. "|" .. #dirs, "other.txt|0")
  eq("url plain", C.file_url("/tmp/a-b_c.~/x.txt"), "file:///tmp/a-b_c.~/x.txt")
  eq("url space and hangul", C.file_url("/t/a b/한"), "file:///t/a%20b/%ED%95%9C")
  eq("url reserved", C.file_url("/t/a#b?c%"), "file:///t/a%23b%3Fc%25")
end

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
