local T = dofile("tests/plugins/stub.lua")
local script = "plugins/offline-downloads/offline-downloads.lua"
local base = (os.getenv("XDG_DATA_HOME") or os.tmpname()) .. "/offline-target"
local home = base .. "/home"
local first = base .. "/first folder"
local second = base .. "/second..folder"
local configured = base .. "/configured"
local vanished = base .. "/vanished"
local data = base .. "/data"

local function quote(s) return "'" .. s:gsub("'", [['\'']]) .. "'" end
local function sh(cmd) assert(os.execute(cmd)) end
local function write(path, content)
  local f = assert(io.open(path, "w"))
  f:write(content or "data")
  f:close()
end
local function mkdirs(path) sh("mkdir -p " .. quote(path)) end
mkdirs(home) mkdirs(first) mkdirs(second) mkdirs(configured) mkdirs(vanished)
mkdirs(data .. "/vivi/plugin-data/offline-downloads")
mkdirs(data .. "/vivi/plugin-data/youtube/bin")
mkdirs(data .. "/vivi/plugin-data/youtube/ffmpeg")
write(data .. "/vivi/plugin-data/youtube/bin/yt-dlp")
write(data .. "/vivi/plugin-data/youtube/ffmpeg/ffmpeg")
write(base .. "/file.txt")
local queue_file = data .. "/vivi/plugin-data/offline-downloads/queue.json"

local getenv = os.getenv
os.getenv = function(k)
  if k == "HOME" then return home end
  if k == "XDG_DATA_HOME" then return data end
  if k == "TMPDIR" then return base end
  return getenv(k)
end

local transfers, made = {}, {}
local hold_probes, held = false, nil
local P

local function arg_after(args, flag)
  for i, v in ipairs(args) do if v == flag then return args[i + 1], i end end
end

local function async(t, cb)
  local args = t.args
  if args[1] == "mkdir" then
    made[#made + 1] = args[3]
    mkdirs(args[3])
    cb(true, { status = 0 })
  elseif args[1] == "cmd" then
    made[#made + 1] = args[#args]
    cb(true, { status = 0 })
  elseif args[1] == "sh" and P and args[3] == P.PROBE then
    local url = args[#args]
    local headers = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 4\r\n"
    if url:find("radio", 1, true) then
      headers = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nicy-name: Radio\r\n"
    elseif url:find(".m3u8", 1, true) then
      headers = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\n"
    end
    if hold_probes then held = function() held = nil cb(true, { status = 0, stdout = headers }) end
    else cb(true, { status = 0, stdout = headers }) end
  elseif args[1] == "curl" and args[2] == "-sL" then
    cb(true, { status = 0, stdout = "https://example.org/radio-live" })
  elseif arg_after(args, "after_move:filepath") then
    local destination = arg_after(args, "-P")
    local name = destination .. "/video.mp4"
    local logfile
    for i, v in ipairs(args) do
      if v == "after_move:filepath" then logfile = args[i + 1] end
    end
    table.insert(transfers, { kind = "ytdlp", file = name, cb = function(status)
      if status == 0 then write(name) write(logfile, name) end
      cb(true, { status = status })
    end })
  elseif args[1] == "sh" and arg_after(args, "-hide_banner") then
    local name = args[#args]
    transfers[#transfers + 1] = { kind = "hls", file = name, cb = function(status)
      if status == 0 then write(name) end
      cb(true, { status = status })
    end }
  elseif args[1] == "sh" and arg_after(args, "-o") then
    local name = arg_after(args, "-o")
    transfers[#transfers + 1] = { kind = "curl", file = name, cb = function(status)
      if status == 0 then write(name) end
      cb(true, { status = status })
    end }
  else
    cb(true, { status = 1, stdout = "", stderr = "" })
  end
  return {}
end

local windows_dirs = nil
local function load(opts)
  P = T.load(script, opts, { ["user-data/vivi/downloads"] = 1 })
  local original = T.utils.file_info
  T.utils.file_info = function(path)
    if windows_dirs and windows_dirs[path] then return { size = 0, is_dir = true, is_file = false } end
    local info = original(path)
    if not info then return nil end
    local result = io.popen("if test -d " .. quote(path) .. "; then echo dir; else echo file; fi")
    local kind = result:read("*l")
    result:close()
    info.is_dir = kind == "dir"
    info.is_file = kind == "file"
    return info
  end
end

T.set_async(async)
load()
local function send(url, target)
  T.messages.enqueue(url, target)
  return P.queue()[#P.queue()]
end
local function complete(kind, file, what)
  local tr = transfers[#transfers]
  assert(tr, "no transfer: " .. what)
  T.eq(tr.kind, kind, what .. " tool")
  T.eq(tr.file, file, what .. " file")
  tr.cb(0)
end
local function reset_queue()
  for i = #P.queue(), 1, -1 do table.remove(P.queue(), i) end
end

-- Older hosts and other scripts send only the URL.
local it = send("https://example.org/default.mp3")
T.eq(it.target, nil, "no target stored for a one-argument message")
complete("curl", home .. "/Downloads/Vivi/default.mp3", "default folder")
T.eq(it.state, "done", "default download done")

it = send("https://example.org/chosen.mp3", first)
complete("curl", first .. "/chosen.mp3", "explicit target")
T.eq(it.state, "done", "targeted download done")
T.eq(P.panel_row(it).path, first .. "/chosen.mp3", "reported path")
send("https://example.org/trailing.mp3", second .. "/")
complete("curl", second .. "/trailing.mp3", "trailing separator")

-- Root is an absolute directory.
local before = #transfers
it = send("https://example.org/vivi-root-target.mp3", "/")
T.eq(#transfers, before + 1, "root target starts")
T.eq(transfers[#transfers].file, "/vivi-root-target.mp3", "root target path")
local root_transfer = transfers[#transfers]
local active_root = P.get_active()
assert(active_root)
it.file = nil
P.job_cancel(P.job_id(it))
root_transfer.cb(1)
T.eq(it.error, "Cancelled", "root download cancelled")

load({ folder = configured })
reset_queue()
send("https://example.org/configured.mp3")
complete("curl", configured .. "/configured.mp3", "configured folder")
send("https://example.org/empty.mp3", "")
complete("curl", configured .. "/empty.mp3", "empty target uses configured folder")

-- Every transfer type uses the per-download directory.
send("https://www.youtube.com/watch?v=target", first)
complete("ytdlp", first .. "/video.mp4", "yt-dlp")
send("https://example.org/radio", first)
T.eq(transfers[#transfers].file:match("^(.*)/[^/]+$"), first, "radio recording folder")
complete("curl", transfers[#transfers].file, "radio")
send("https://example.org/index.m3u8", second)
T.eq(transfers[#transfers].file:match("^(.*)/[^/]+$"), second, "HLS folder")
complete("hls", transfers[#transfers].file, "HLS")
send("https://example.org/list.pls", second)
T.eq(transfers[#transfers].file:match("^(.*)/[^/]+$"), second, "playlist recording folder")
complete("curl", transfers[#transfers].file, "playlist")

-- Queued downloads keep their own directories; the same URL may go to different ones.
send("https://example.org/same.mp3", first)
send("https://example.org/same.mp3", second)
send("https://example.org/same.mp3")
local count = #P.queue()
send("https://example.org/same.mp3", first .. "/")
T.eq(#P.queue(), count, "same URL and directory is a duplicate")
send("https://example.org/same.mp3")
T.eq(#P.queue(), count, "same URL without target is a duplicate")
complete("curl", first .. "/same.mp3", "first queued target")
complete("curl", second .. "/same.mp3", "second queued target")
complete("curl", configured .. "/same.mp3", "queued default")

-- Reject unsafe or unavailable targets without falling back.
reset_queue()
before = #transfers
local invalid = {
  "relative/dir", "~/Downloads", first .. "/..", first .. "/../second..folder",
  base .. "/missing", base .. "/file.txt", first .. "/x\nname", first .. "/x" .. string.char(0),
  first .. "/x" .. string.char(127), first .. "/x" .. string.char(194, 133),
}
for i, bad in ipairs(invalid) do
  T.calls = {}
  it = send("https://example.org/bad" .. i .. ".mp3", bad)
  T.eq(it.state, "failed", "reject target " .. i)
  T.ok((it.error or ""):find('"target"', 1, true) ~= nil, "target error " .. i)
  local reported = false
  for _, c in ipairs(T.calls) do
    if c[1] == "script-message" and c[2] == "vivi-download" then
      reported = T.json_decode(c[5]).state == "failed"
    end
  end
  T.ok(reported, "rejection reported " .. i)
  P.job_retry(P.job_id(it))
  T.eq(it.state, "failed", "retry still rejects target " .. i)
end
T.eq(#transfers, before, "rejected targets start no transfer")
for _, d in ipairs(made) do T.ok(d ~= base .. "/missing", "missing target is not created") end

-- Disappears during probing or before the queued download starts.
reset_queue()
hold_probes = true
it = send("https://example.org/radio-removed", vanished)
hold_probes = false
sh("rmdir " .. quote(vanished))
before = #transfers
assert(held)()
T.eq(it.state, "failed", "removed during probe fails")
T.eq(it.error, '"target" must be an existing absolute directory without ".."', "removed target error")
mkdirs(vanished)
send("https://example.org/blocker.mp3", first)
local blocker = transfers[#transfers]
local waiting = send("https://www.youtube.com/watch?v=removed", vanished)
sh("rmdir " .. quote(vanished))
blocker.cb(0)
T.eq(waiting.state, "failed", "removed while queued fails")
T.eq(#transfers, before + 1, "only the blocking download started")

-- Pause, retry and restart preserve the target; legacy saved items use the default.
reset_queue()
it = send("https://example.org/persistent.mp3", first)
P.job_pause(P.job_id(it))
transfers[#transfers].cb(1)
T.eq(it.state, "paused", "paused")
local pending = P.enqueue("https://example.org/persistent-wait.mp3", nil, second)
T.eq(pending.kind, "file", "queued item")
-- pending starts immediately because nothing is active; pause it too.
P.job_pause(P.job_id(pending))
transfers[#transfers].cb(1)
local f = assert(io.open(queue_file, "r"))
local saved = T.json_decode(f:read("*a"))
f:close()
saved.items[#saved.items + 1] = { id = 500, url = "https://example.org/legacy.mp3", kind = "file",
  state = "paused", added = 1 }
write(queue_file, T.json_encode(saved))
load({ folder = configured })
T.eq(#P.queue(), 3, "queue restored")
T.eq(P.queue()[1].target, first, "target restored")
for i = 1, 3 do
  local q = P.queue()[i]
  P.job_resume(P.job_id(q))
  if i == 1 then transfers[#transfers].cb(1)
    T.eq(q.state, "failed", "failed transfer")
    P.job_retry(P.job_id(q))
    complete("curl", first .. "/persistent.mp3", "retry after restart")
  elseif i == 2 then complete("curl", second .. "/persistent-wait.mp3", "restart second target")
  else complete("curl", configured .. "/legacy.mp3", "legacy queue item") end
end

-- Windows: drive letters and UNC shares are absolute; drive-relative paths are not.
reset_queue()
write(queue_file, '{"items":[]}')
local config = package.config
package.config = string.char(92) .. config:sub(2)
load({ folder = configured })
local drive = [[C:\Media]]
local unc = [[\\server\share\media]]
windows_dirs = { [drive] = true, [unc] = true, [drive .. [[\..\Other]]] = true,
  ["C:Media"] = true, [string.char(92) .. "Media"] = true }
P.set_active({ item = {}, t0 = 0 })
it = send("https://example.org/win1.mp3", drive)
T.eq(it.state, "pending", "Windows drive target")
T.eq(it.target, drive, "Windows drive stored")
it = send("https://example.org/win2.mp3", unc)
T.eq(it.state, "pending", "Windows UNC target")
for i, bad in ipairs({ drive .. [[\..\Other]], "C:Media", [[\Media]] }) do
  it = send("https://example.org/winbad" .. i .. ".mp3", bad)
  T.eq(it.state, "failed", "Windows rejects target " .. i)
end
package.config = config
windows_dirs = nil

os.getenv = getenv
sh("rm -rf " .. quote(base))
T.done("offline-downloads target")
