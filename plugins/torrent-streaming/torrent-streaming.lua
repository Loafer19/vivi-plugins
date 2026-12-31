-- @name Torrent Streaming
-- @version 1.0.3
-- @author Vivi
-- @description Stream magnet links and .torrent files via a local rqbit helper (127.0.0.1).
--
-- Keys:
--   Alt+T        stream a magnet link or .torrent path from the clipboard
--   Alt+Shift+T  show active torrents (Downloads panel in Vivi, OSD in plain mpv)
--
-- Powered by rqbit (https://github.com/ikatson/rqbit):
--   - Uses a system rqbit on PATH when present, otherwise downloads the official standalone
--     binary on first use into $XDG_DATA_HOME/vivi/plugin-data/torrent-streaming/bin/.
--   - Starts lazily on first torrent open, binds strictly to 127.0.0.1:<port> (never 0.0.0.0),
--     and stops cleanly on mpv shutdown so there is no background seeding after exit.
--   - By default ("Keep files (resume later)"), downloaded/partial files and rqbit session
--     state are kept on disk so reopening the same magnet/.torrent resumes without re-downloading.
--     Set cleanup_policy to "Delete on exit" for temporary streaming.
--
-- General-purpose BitTorrent client with no built-in search or indexers. Use only with
-- content you have the right to download and stream.

local mp = require "mp"
local options = require "mp.options"
local utils = require "mp.utils"

local ID = "torrent-streaming"
local NAME = "Torrent Streaming"
local RQBIT_TAG = "v9.1.0"
local RELEASES = "https://github.com/ikatson/rqbit/releases/download/" .. RQBIT_TAG .. "/"

local o = {
  source_input = "",
  folder = "",
  cleanup_policy = "Keep files (resume later)",
  multi_file_mode = "Ask (file picker)",
  port = "3039",
  disable_dht = false,
  download_limit_kbps = "0",
  upload_limit_kbps = "0",
  rqbit_source = "Auto (system if present, else managed)",
  pkgdir = "", -- set by Vivi
}

local windows = package.config:sub(1, 1) == "\\"
local SEP = windows and "\\" or "/"
local EXE = windows and ".exe" or ""
local HOME = os.getenv("HOME") or os.getenv("USERPROFILE") or "."
local DATA_HOME = windows and os.getenv("LOCALAPPDATA") or os.getenv("XDG_DATA_HOME")
if not DATA_HOME or DATA_HOME == "" then
  DATA_HOME = HOME .. SEP .. ".local" .. SEP .. "share"
end
local DATA = DATA_HOME .. SEP .. "vivi" .. SEP .. "plugin-data" .. SEP .. ID
local BIN_DIR = DATA .. SEP .. "bin"
local SESSION_DIR = DATA .. SEP .. "session"
local MANAGED = BIN_DIR .. SEP .. "rqbit" .. EXE

local VIDEO_EXT = {
  mkv = true, mp4 = true, webm = true, avi = true, mov = true, m4v = true,
  ts = true, m2ts = true, flv = true, wmv = true, ogv = true, mpg = true, mpeg = true,
}
local AUDIO_EXT = {
  mp3 = true, flac = true, ogg = true, opus = true, m4a = true, wav = true, aac = true,
}

-- Runtime state
local rqbit_bin = nil        -- { path, version, kind = "system" | "managed" }
local resolving_bin = nil    -- pending callbacks while resolving/downloading rqbit
local server_job = nil       -- async subprocess handle for rqbit server
local starting_server = nil  -- pending callbacks while starting rqbit server
local server_ready = false
local server_port = nil      -- port the running server is bound to
local torrents = {}          -- info_hash -> torrent record
local torrent_order = {}     -- list of info_hash in insertion order
local poll_timer = nil
local polling_inflight = false
local active_stream_hash = nil
local last_cfg = {}

-- Dialog state (Vivi native browser/picker dialog via vivi-dialog / vivi-ui)
local D = {
  open = false,
  mode = "torrents", -- "torrents" | "files"
  hash = nil,        -- selected torrent info_hash when mode == "files"
  rows = {},         -- backing objects for current dialog rows
  sel = nil,
  query = "",
}

-- Helpers

local function truthy(v)
  return v == true or v == "yes" or v == "true" or v == "1" or v == 1
end

local function trim(s)
  return tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function has_panel()
  local v = mp.get_property("user-data/vivi/downloads", "")
  return v == "1" or v == "yes" or v == "true"
end

local function toast(msg, secs)
  mp.msg.info(msg)
  if has_panel() then
    mp.commandv("script-message", "vivi-toast", msg, tostring(secs or 4))
  else
    mp.osd_message(msg, secs or 4)
  end
end

local function notify(title, body)
  if has_panel() then
    mp.commandv("script-message", "vivi-notify", ID, title, body or "")
  else
    mp.osd_message(body and (title .. ": " .. body) or title, 5)
  end
end

local function human(n)
  n = tonumber(n) or 0
  if n < 0 then n = 0 end
  local u = { "B", "KB", "MB", "GB", "TB" }
  local i = 1
  while n >= 1024 and i < #u do
    n = n / 1024
    i = i + 1
  end
  if i == 1 then return string.format("%d %s", math.floor(n + 0.5), u[i]) end
  return string.format(n >= 100 and "%.0f %s" or "%.1f %s", n, u[i])
end

local function valid_port(p)
  local n = math.floor(tonumber(p) or 0)
  if n >= 1024 and n <= 65535 then return n end
  return 3039
end

local function delete_on_exit()
  return trim(o.cleanup_policy):lower():find("delete", 1, true) ~= nil
end

local function play_all_mode()
  return trim(o.multi_file_mode):lower():find("playlist", 1, true) ~= nil
end

local function download_folder()
  local f = trim(o.folder)
  if f ~= "" then
    if f:sub(1, 2) == "~/" or f:sub(1, 2) == "~\\" then
      f = HOME .. SEP .. f:sub(3)
    end
    return f
  end
  return HOME .. SEP .. "Downloads" .. SEP .. "Vivi Torrents"
end

local function base_url()
  return "http://127.0.0.1:" .. tostring(server_port or valid_port(o.port))
end

local function run(args, cb)
  return mp.command_native_async({
    name = "subprocess",
    args = args,
    playback_only = false,
    capture_stdout = true,
    capture_stderr = true,
  }, function(ok, res, err)
    if not ok then
      cb({ status = -1, stdout = "", stderr = tostring(err or "subprocess failed") })
    else
      cb(res or { status = -1, stdout = "", stderr = "" })
    end
  end)
end

local function mkdir(path, cb)
  if utils.file_info(path) then return cb(true) end
  if windows then
    local wp = path:gsub("/", "\\")
    run({ "cmd", "/c", 'if not exist "' .. wp .. '" mkdir "' .. wp .. '"' }, function(r) cb(r.status == 0) end)
  else
    run({ "mkdir", "-p", path }, function(r) cb(r.status == 0) end)
  end
end

local function mpv_at_least(ver, minor)
  local a, b = tostring(ver or ""):match("(%d+)%.(%d+)")
  a, b = tonumber(a), tonumber(b)
  if not a or not b then return false end
  return a > 0 or b >= minor
end

local function loadfile(url, title, mode)
  mode = mode or "replace"
  if title and title ~= "" then
    local opts = "force-media-title=%" .. #title .. "%" .. title
    if mpv_at_least(mp.get_property("mpv-version", ""), 38) then
      mp.command_native({ "loadfile", url, mode, -1, opts })
    else
      mp.command_native({ "loadfile", url, mode, opts })
    end
  else
    mp.commandv("loadfile", url, mode)
  end
end

-- Input parsing & media file helpers

local function url_decode(s)
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function strip_quotes(s)
  s = trim(s)
  if (#s >= 2) and ((s:sub(1, 1) == '"' and s:sub(-1) == '"') or (s:sub(1, 1) == "'" and s:sub(-1) == "'")) then
    return trim(s:sub(2, -2))
  end
  return s
end

local function is_magnet(s)
  s = strip_quotes(s)
  local low = s:lower()
  if not low:match("^magnet:%?") then return false end
  return low:find("xt=urn:btih:", 1, true) ~= nil or low:find("xt=urn:btmh:", 1, true) ~= nil
end

local function normalize_torrent_path(s)
  s = strip_quotes(s)
  if s:lower():match("^file://") then
    s = url_decode(s:sub(8))
    if windows and s:match("^/[A-Za-z]:") then s = s:sub(2) end
  end
  if s:sub(1, 2) == "~/" or s:sub(1, 2) == "~\\" then
    s = HOME .. SEP .. s:sub(3)
  end
  return s
end

local function is_torrent_file(s)
  s = normalize_torrent_path(s)
  if s == "" then return false end
  if s:lower():match("^https?://") then return false end
  return s:lower():match("%.torrent$") ~= nil
end

-- mpv / Vivi treat "magnet:?..." as a relative path and may prefix the working
-- directory ("/home/user/magnet:?xt=..."). Strip such a directory prefix.
local function unwrap_magnet(s)
  local i = s:lower():find("magnet:?", 1, true)
  if i and i > 1 then
    local prev = s:sub(i - 1, i - 1)
    if prev == "/" or prev == "\\" then return s:sub(i) end
  end
  return s
end

local function classify_input(s)
  local raw = strip_quotes(s)
  if not raw:lower():match("^https?://") then raw = unwrap_magnet(raw) end
  if raw == "" then return nil, "empty input" end
  if is_magnet(raw) then return "magnet", raw end
  if is_torrent_file(raw) then return "torrent", normalize_torrent_path(raw) end
  if raw:lower():match("^https?://") then
    local path = raw:lower():gsub("[?#].*$", "")
    if path:match("%.torrent$") then return "remote", raw end
  end
  return nil, "expected a magnet:? link, local .torrent file or http(s) .torrent URL"
end

local function magnet_name(uri)
  local dn = tostring(uri or ""):match("[?&]dn=([^&]+)")
  if not dn then return nil end
  return url_decode(dn:gsub("%+", " "))
end

local function media_kind(name)
  local ext = tostring(name or ""):lower():match("%.([a-z0-9]+)$")
  if not ext then return nil end
  if VIDEO_EXT[ext] then return "video" end
  if AUDIO_EXT[ext] then return "audio" end
  return nil
end

-- Natural sort key: pads numeric runs so "ep2.mkv" < "ep10.mkv".
local function nat_key(s)
  return tostring(s or ""):lower():gsub("%d+", function(d)
    return string.format("%012d", tonumber(d) or 0)
  end)
end

local function natural_less(a, b)
  return nat_key(a) < nat_key(b)
end

local function select_media_files(files)
  local out = {}
  for i, f in ipairs(files or {}) do
    local name = f.name or (type(f.components) == "table" and table.concat(f.components, "/")) or ("file_" .. i)
    local kind = media_kind(name)
    if kind then
      out[#out + 1] = {
        idx = i - 1, -- rqbit uses 0-based file indices
        name = name,
        short = name:match("([^/\\]+)$") or name,
        length = tonumber(f.length) or 0,
        kind = kind,
        components = f.components,
      }
    end
  end
  table.sort(out, function(a, b)
    if a.kind ~= b.kind then return a.kind == "video" end
    return natural_less(a.name, b.name)
  end)
  return out
end

local function join_path(base, components, fallback_name)
  if not base or base == "" then return "" end
  local b = base:gsub("[/\\]+$", "")
  if type(components) == "table" and #components > 0 then
    return b .. SEP .. table.concat(components, SEP)
  end
  if fallback_name and fallback_name ~= "" then
    return b .. SEP .. fallback_name:gsub("[/\\]", SEP)
  end
  return b
end

-- rqbit binary discovery & on-demand download

local function system_candidates()
  local c = { "rqbit" .. EXE }
  if windows then
    local pf = os.getenv("ProgramFiles")
    if pf then c[#c + 1] = pf .. "\\rqbit\\rqbit.exe" end
    c[#c + 1] = HOME .. "\\.cargo\\bin\\rqbit.exe"
  else
    for _, d in ipairs({ "/usr/local/bin", "/usr/bin", "/opt/homebrew/bin", HOME .. "/.cargo/bin", HOME .. "/.local/bin" }) do
      c[#c + 1] = d .. "/rqbit"
    end
  end
  return c
end

local function probe_rqbit(bin, cb)
  run({ bin, "--version" }, function(r)
    if r.status == 0 then
      local v = trim(r.stdout or r.stderr or ""):match("rqbit%s+(%S+)") or trim(r.stdout or ""):match("^(%S+)")
      if v and v ~= "" then return cb(v) end
    end
    cb(nil)
  end)
end

local function find_system(cb)
  local list = system_candidates()
  local i = 0
  local function nxt()
    i = i + 1
    if not list[i] then return cb(nil) end
    probe_rqbit(list[i], function(v)
      if v then cb({ path = list[i], version = v, kind = "system" }) else nxt() end
    end)
  end
  nxt()
end

local function asset_name(cb)
  if windows then
    local arch = (os.getenv("PROCESSOR_ARCHITEW6432") or os.getenv("PROCESSOR_ARCHITECTURE") or ""):upper()
    if arch == "ARM64" then
      return cb(nil, "no prebuilt rqbit Windows ARM64 binary; install rqbit on PATH")
    end
    return cb("rqbit.exe")
  end
  run({ "uname", "-sm" }, function(r)
    local s = r.stdout or ""
    if s:match("Darwin") then cb("rqbit-osx-universal")
    elseif s:match("x86_64") or s:match("amd64") then cb("rqbit-linux-amd64")
    elseif s:match("aarch64") or s:match("arm64") then cb("rqbit-linux-arm64")
    elseif s:match("armv7") or s:match("arm") then cb("rqbit-linux-arm-v7")
    else cb(nil, "no prebuilt rqbit binary for " .. trim(s)) end
  end)
end

local function remote_size(url, cb)
  run({ "curl", "-sIL", "--max-time", "10", url }, function(r)
    local n
    for v in (r.stdout or ""):gmatch("[Cc]ontent%-[Ll]ength:%s*(%d+)") do n = tonumber(v) end
    cb(n)
  end)
end

local function install_managed(cb)
  asset_name(function(asset, err)
    if not asset then return cb(nil, err) end
    local url = RELEASES .. asset
    mkdir(BIN_DIR, function(ok)
      if not ok then return cb(nil, "could not create " .. BIN_DIR) end
      remote_size(url, function(sz)
        local tmp = MANAGED .. ".part"
        toast("Downloading rqbit " .. RQBIT_TAG .. (sz and (" (" .. human(sz) .. ")") or "") .. "…", 8)
        run({ "curl", "-fsSL", "--connect-timeout", "20", "--retry", "2", "-o", tmp, url }, function(r)
          if r.status ~= 0 then
            os.remove(tmp)
            return cb(nil, "rqbit download failed: " .. trim(r.stderr or "curl error"))
          end
          os.remove(MANAGED)
          local renamed, rerr = os.rename(tmp, MANAGED)
          if not renamed then
            os.remove(tmp)
            return cb(nil, "failed to save rqbit: " .. tostring(rerr))
          end
          local function finish()
            probe_rqbit(MANAGED, function(v)
              if not v then
                os.remove(MANAGED)
                return cb(nil, "downloaded rqbit binary did not run")
              end
              toast("rqbit " .. v .. " ready", 3)
              cb({ path = MANAGED, version = v, kind = "managed" })
            end)
          end
          if windows then finish() else run({ "chmod", "755", MANAGED }, finish) end
        end)
      end)
    end)
  end)
end

local function ensure_rqbit(cb)
  if rqbit_bin then return cb(rqbit_bin) end
  if resolving_bin then resolving_bin[#resolving_bin + 1] = cb return end
  resolving_bin = { cb }
  local function done(b, err)
    rqbit_bin = b
    local wait = resolving_bin or {}
    resolving_bin = nil
    for _, fn in ipairs(wait) do fn(b, err) end
  end
  local src = trim(o.rqbit_source)
  local function use_managed()
    if utils.file_info(MANAGED) then
      probe_rqbit(MANAGED, function(v)
        if v then return done({ path = MANAGED, version = v, kind = "managed" }) end
        install_managed(done)
      end)
    else
      install_managed(done)
    end
  end
  if src == "Managed" then
    use_managed()
  elseif src == "System" then
    find_system(function(b)
      if b then done(b) else done(nil, "rqbit not found on PATH (source is set to System)") end
    end)
  else
    find_system(function(b)
      if b then done(b) else use_managed() end
    end)
  end
end

-- HTTP REST API helpers (strictly 127.0.0.1)

local function api_request(method, path, body, cb, timeout_secs)
  local args = {
    "curl", "-sS",
    "--max-time", tostring(timeout_secs or 30),
    "-X", method,
    "-w", "\n%{http_code}",
  }
  if type(body) == "table" and body.file then
    args[#args + 1] = "--data-binary"
    args[#args + 1] = "@" .. body.file
  elseif type(body) == "table" and body.raw then
    args[#args + 1] = "--data-raw"
    args[#args + 1] = body.raw
  elseif type(body) == "table" and body.json then
    args[#args + 1] = "-H"
    args[#args + 1] = "Content-Type: application/json"
    args[#args + 1] = "--data-raw"
    args[#args + 1] = utils.format_json(body.json)
  end
  args[#args + 1] = base_url() .. path
  run(args, function(r)
    if r.status ~= 0 then
      return cb(nil, 0, trim(r.stderr or "curl failed"))
    end
    local out = r.stdout or ""
    local body_str, code_str = out:match("^(.*)\n(%d%d%d)$")
    local code = tonumber(code_str) or 0
    if not body_str then body_str = out end
    local parsed = body_str ~= "" and utils.parse_json(body_str) or {}
    if code >= 200 and code < 300 then
      cb(parsed, code, nil)
    else
      local msg = (type(parsed) == "table" and (parsed.human_readable or parsed.error)) or trim(body_str)
      if msg == "" then msg = "HTTP " .. tostring(code) end
      cb(nil, code, msg)
    end
  end)
end

-- rqbit server lifecycle

local function server_args(bin_path)
  local port = valid_port(o.port)
  local args = {
    bin_path,
    "--http-api-listen-addr", "127.0.0.1:" .. tostring(port),
    "--disable-upnp-port-forward",
  }
  if truthy(o.disable_dht) then
    args[#args + 1] = "--disable-dht"
  end
  local dl = math.floor(tonumber(o.download_limit_kbps) or 0)
  if dl > 0 then
    args[#args + 1] = "--ratelimit-download"
    args[#args + 1] = tostring(dl * 1024)
  end
  local ul = math.floor(tonumber(o.upload_limit_kbps) or 0)
  if ul > 0 then
    args[#args + 1] = "--ratelimit-upload"
    args[#args + 1] = tostring(ul * 1024)
  end
  args[#args + 1] = "server"
  args[#args + 1] = "start"
  args[#args + 1] = "--persistence-location"
  args[#args + 1] = SESSION_DIR
  args[#args + 1] = download_folder()
  return args, port
end

local function stop_server(sync_delete)
  if poll_timer then
    poll_timer:kill()
    poll_timer = nil
  end
  if sync_delete and server_ready and delete_on_exit() then
    for _, hash in ipairs(torrent_order) do
      local t = torrents[hash]
      if t and t.added_this_session then
        mp.command_native({
          name = "subprocess",
          args = { "curl", "-sS", "--max-time", "3", "-X", "POST", base_url() .. "/torrents/" .. hash .. "/delete" },
          playback_only = false,
          capture_stdout = true,
          capture_stderr = true,
        })
      end
    end
  end
  if server_job then
    mp.abort_async_command(server_job)
    server_job = nil
  end
  server_ready = false
  server_port = nil
end

local function ensure_server(cb)
  if server_ready and server_job then return cb(true) end
  if starting_server then starting_server[#starting_server + 1] = cb return end
  starting_server = { cb }
  local function done(ok, err)
    local wait = starting_server or {}
    starting_server = nil
    for _, fn in ipairs(wait) do fn(ok, err) end
  end

  -- Check if rqbit is already listening on our configured port.
  server_port = valid_port(o.port)
  api_request("GET", "/", nil, function(j)
    if type(j) == "table" and j.server == "rqbit" then
      server_ready = true
      return done(true)
    end
    ensure_rqbit(function(bin, err)
      if not bin then return done(false, err) end
      mkdir(SESSION_DIR, function(ok1)
        if not ok1 then return done(false, "could not create session dir " .. SESSION_DIR) end
        mkdir(download_folder(), function(ok2)
          if not ok2 then return done(false, "could not create download folder " .. download_folder()) end
          local args, port = server_args(bin.path)
          server_port = port
          mp.msg.info("starting rqbit on 127.0.0.1:" .. tostring(port))
          server_job = mp.command_native_async({
            name = "subprocess",
            args = args,
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
          }, function(_, res)
            server_job = nil
            server_ready = false
            if res and res.status and res.status ~= 0 and not res.killed_by_us then
              mp.msg.warn("rqbit exited: " .. tostring(res.status) .. " " .. trim(res.stderr or ""))
            end
          end)

          local tries = 0
          local function wait_ready()
            tries = tries + 1
            api_request("GET", "/", nil, function(info)
              if type(info) == "table" and info.server == "rqbit" then
                server_ready = true
                return done(true)
              end
              if not server_job then
                return done(false, "rqbit server exited unexpectedly (port " .. tostring(port) .. " may be in use)")
              end
              if tries >= 32 then
                stop_server(false)
                return done(false, "rqbit server did not respond on 127.0.0.1:" .. tostring(port))
              end
              mp.add_timeout(0.25, wait_ready)
            end, 2)
          end
          mp.add_timeout(0.2, wait_ready)
        end)
      end)
    end)
  end, 2)
end

-- Downloads panel & top-bar indicator

local function extract_eta(tr)
  if type(tr) == "number" then return math.max(0, math.floor(tr)) end
  if type(tr) == "table" then
    if type(tr.duration) == "table" and tonumber(tr.duration.secs) then
      return math.max(0, math.floor(tonumber(tr.duration.secs)))
    end
    if tonumber(tr.secs) then return math.max(0, math.floor(tonumber(tr.secs))) end
  end
  return nil
end

local function panel_row(t, st)
  st = st or t.stats or {}
  local total = tonumber(st.total_bytes) or t.total_bytes or 0
  local done = tonumber(st.progress_bytes) or 0
  local progress = total > 0 and math.min(1, done / total) or 0
  local state = "queued"
  if t.cancelled then
    state = "cancelled"
  elseif st.finished then
    state = "done"
    progress = 1
    if total > 0 then done = total end
  elseif st.state == "paused" then
    state = "paused"
  elseif st.state == "error" or (st.error and st.error ~= "") then
    state = "failed"
  elseif st.state == "live" or st.state == "initializing" then
    state = "active"
  end

  local speed = 0
  local peers, seeds = 0, 0
  local eta = nil
  if type(st.live) == "table" then
    if type(st.live.download_speed) == "table" then
      speed = math.floor((tonumber(st.live.download_speed.mbps) or 0) * 1024 * 1024)
    end
    if type(st.live.snapshot) == "table" and type(st.live.snapshot.peer_stats) == "table" then
      peers = tonumber(st.live.snapshot.peer_stats.live) or 0
      seeds = tonumber(st.live.snapshot.peer_stats.live_seeders) or 0
    end
    eta = extract_eta(st.live.time_remaining)
  end

  local subtitle = "Torrent"
  if state == "active" then
    if st.state == "initializing" then
      subtitle = "Torrent · Checking files"
    elseif peers > 0 then
      subtitle = string.format("Torrent · %d %s (%d %s)",
        peers, peers == 1 and "peer" or "peers",
        seeds, seeds == 1 and "seed" or "seeds")
    else
      subtitle = "Torrent · Finding peers"
    end
  elseif state == "done" then
    subtitle = "Torrent · Saved"
  elseif state == "paused" then
    subtitle = "Torrent · Paused"
  end

  local path = ""
  if t.active_file and t.output_folder then
    path = join_path(t.output_folder, t.active_file.components, t.active_file.name)
  elseif t.media and #t.media == 1 and t.output_folder then
    path = join_path(t.output_folder, t.media[1].components, t.media[1].name)
  elseif t.output_folder then
    path = t.output_folder
  end

  local detail = ""
  if state == "done" and total > 0 then
    detail = "Saved · " .. human(total)
  elseif state == "active" and total == 0 then
    detail = "Resolving metadata…"
  end

  return {
    title = (t.active_file and t.active_file.short) or t.name or t.info_hash,
    subtitle = subtitle,
    state = state,
    done = done,
    total = total,
    progress = progress,
    speed = speed,
    eta = eta,
    path = path,
    error = tostring(st.error or t.error or ""),
    detail = detail,
    can_pause = true,
    can_discard = true,
    done_title = "Torrent finished",
  }
end

local function report_torrent(t)
  if not has_panel() or not t or not t.info_hash then return end
  mp.commandv("script-message", "vivi-download", ID, t.info_hash, utils.format_json(panel_row(t, t.stats)))
end

local function unreport_torrent(hash)
  if not has_panel() or not hash then return end
  mp.commandv("script-message", "vivi-download-remove", ID, hash)
end

local function update_indicator(t)
  if not has_panel() then return end
  if not t or not t.stats or t.stats.finished or t.info_hash ~= active_stream_hash then
    mp.commandv("script-message", "vivi-indicator-clear", ID, "stream")
    return
  end
  local st = t.stats
  local total = tonumber(st.total_bytes) or 0
  local done = tonumber(st.progress_bytes) or 0
  local pct = total > 0 and math.floor((done / total) * 100 + 0.5) or 0
  local speed = 0
  local peers = 0
  if type(st.live) == "table" then
    if type(st.live.download_speed) == "table" then
      speed = math.floor((tonumber(st.live.download_speed.mbps) or 0) * 1024 * 1024)
    end
    if type(st.live.snapshot) == "table" and type(st.live.snapshot.peer_stats) == "table" then
      peers = tonumber(st.live.snapshot.peer_stats.live) or 0
    end
  end
  local label = string.format("%d%% · %s/s", pct, human(speed))
  local tip = string.format("%s — %d%% (%s / %s) · %d peers",
    t.name or "Torrent", pct, human(done), human(total), peers)
  mp.commandv("script-message", "vivi-indicator", ID, "stream",
    utils.format_json({ icon = "download", label = label, tip = tip }))
end

-- Forward declaration for dialog refresh
local refresh_dialog

local function poll_once()
  if not server_ready or polling_inflight then return end
  local hashes = {}
  for _, h in ipairs(torrent_order) do
    local t = torrents[h]
    if t and not t.removed and not (t.stats and t.stats.finished) then
      hashes[#hashes + 1] = h
    end
  end
  if #hashes == 0 then
    if poll_timer then poll_timer:kill() poll_timer = nil end
    return
  end

  polling_inflight = true
  local idx = 0
  local function nxt()
    idx = idx + 1
    local h = hashes[idx]
    if not h then
      polling_inflight = false
      if D.open then refresh_dialog() end
      return
    end
    local t = torrents[h]
    if not t or t.removed then return nxt() end
    api_request("GET", "/torrents/" .. h .. "/stats/v1", nil, function(st)
      if type(st) == "table" then
        local was_done = t.stats and t.stats.finished
        t.stats = st
        if tonumber(st.total_bytes) and tonumber(st.total_bytes) > 0 then
          t.total_bytes = tonumber(st.total_bytes)
        end
        report_torrent(t)
        if h == active_stream_hash then update_indicator(t) end
        if st.finished and not was_done then
          notify("Torrent finished", t.name or h)
        end
      end
      nxt()
    end, 5)
  end
  nxt()
end

local function ensure_polling()
  if poll_timer then return end
  poll_timer = mp.add_periodic_timer(2, poll_once)
end

-- Torrent registration & playback

local function stream_url(info_hash, file_idx)
  return base_url() .. "/torrents/" .. tostring(info_hash) .. "/stream/" .. tostring(file_idx)
end

local function parse_local_stream_url(url)
  if type(url) ~= "string" then return nil end
  local port, hash, idx = url:match("^http://127%.0%.0%.1:(%d+)/torrents/([^/]+)/stream/(%d+)$")
  if not port or not hash or not idx then return nil end
  if tonumber(port) ~= valid_port(o.port) then return nil end
  return hash, tonumber(idx)
end

local function register_torrent(details, source_kind, source_val, added_now)
  if type(details) ~= "table" or not details.info_hash then return nil end
  local h = tostring(details.info_hash)
  local t = torrents[h]
  if not t then
    t = { info_hash = h }
    torrents[h] = t
    torrent_order[#torrent_order + 1] = h
  end
  t.id = details.id
  t.name = details.name or t.name or (source_kind == "magnet" and magnet_name(source_val)) or h
  t.output_folder = details.output_folder or t.output_folder or download_folder()
  t.files = details.files or t.files or {}
  t.media = select_media_files(t.files)
  t.total_bytes = 0
  for _, f in ipairs(t.files) do t.total_bytes = t.total_bytes + (tonumber(f.length) or 0) end
  if source_kind then t.source_kind = source_kind end
  if source_val then t.source_val = source_val end
  if added_now then t.added_this_session = true end
  t.removed = false
  t.cancelled = false
  return t
end

local function push_media_meta(t, files)
  if not has_panel() then return end
  local items = {}
  for _, f in ipairs(files) do
    items[#items + 1] = {
      url = stream_url(t.info_hash, f.idx),
      title = f.short,
      artist = t.name or "",
      kind = f.kind,
    }
  end
  if #items > 0 then
    mp.commandv("script-message", "vivi-media-meta", ID, utils.format_json({ items = items }))
  end
end

local function play_files(t, files, mode)
  if not t or not files or #files == 0 then return end
  mode = mode or "replace"
  t.active_file = files[1]
  active_stream_hash = t.info_hash
  push_media_meta(t, files)
  for i, f in ipairs(files) do
    local u = stream_url(t.info_hash, f.idx)
    local m = (i == 1 and mode == "replace") and "replace" or "append-play"
    loadfile(u, f.short, m)
  end
  report_torrent(t)
  ensure_polling()
  poll_once()
end

-- Native Vivi file-picker / torrent browser dialog (vivi-dialog)

local function send_dialog(payload)
  mp.commandv("script-message", "vivi-dialog", ID, utils.format_json(payload))
end

local function dialog_rows()
  local out = {}
  if D.mode == "files" and D.hash and torrents[D.hash] then
    local t = torrents[D.hash]
    D.rows = t.media or {}
    local fp = type(t.stats) == "table" and type(t.stats.file_progress) == "table" and t.stats.file_progress or {}
    for i, f in ipairs(D.rows) do
      local done = tonumber(fp[f.idx + 1]) or 0
      local pct = f.length > 0 and math.floor((done / f.length) * 100 + 0.5) or 0
      local badge = pct >= 100 and "Saved" or (pct > 0 and (pct .. "%") or "")
      out[#out + 1] = {
        title = f.short,
        sub = human(f.length) .. (f.name ~= f.short and (" · " .. f.name) or ""),
        dur = "",
        badge = badge,
        selected = i == D.sel,
      }
    end
  else
    D.mode = "torrents"
    D.rows = {}
    for _, h in ipairs(torrent_order) do
      local t = torrents[h]
      if t and not t.removed then
        D.rows[#D.rows + 1] = t
        local st = t.stats or {}
        local total = tonumber(st.total_bytes) or t.total_bytes or 0
        local done = tonumber(st.progress_bytes) or 0
        local pct = total > 0 and math.floor((done / total) * 100 + 0.5) or 0
        local badge = st.finished and "Saved" or (st.state == "paused" and "Paused" or (pct .. "%"))
        local n = #(t.media or {})
        out[#out + 1] = {
          title = t.name or h,
          sub = string.format("%d media %s · %s", n, n == 1 and "file" or "files", human(total)),
          dur = "",
          badge = badge,
          selected = #D.rows == D.sel,
        }
      end
    end
  end
  return out
end

local function dialog_detail()
  if not D.sel or not D.rows[D.sel] then return "" end
  if D.mode == "files" then
    local t = torrents[D.hash]
    local f = D.rows[D.sel]
    local lines = {
      f.short,
      "",
      "Torrent: " .. (t and t.name or ""),
      "Path: " .. f.name,
      "Size: " .. human(f.length),
      "Type: " .. f.kind,
      "Cleanup: " .. (delete_on_exit() and "Delete on exit" or "Keep files (resume later)"),
    }
    return table.concat(lines, "\n")
  else
    local t = D.rows[D.sel]
    local lines = {
      t.name or t.info_hash,
      "",
      "Info hash: " .. t.info_hash,
      "Media files: " .. tostring(#(t.media or {})),
      "Total size: " .. human(t.total_bytes),
      "Folder: " .. tostring(t.output_folder or download_folder()),
    }
    return table.concat(lines, "\n")
  end
end

refresh_dialog = function(status_msg)
  if not D.open then return end
  local rows = dialog_rows()
  local actions = {}
  if D.mode == "files" then
    actions = { "‹ Torrents", "Queue all", "Delete torrent" }
  else
    actions = { "Paste clipboard", "Delete torrent" }
  end
  local status = status_msg
  if not status then
    if D.mode == "files" and D.hash and torrents[D.hash] then
      status = string.format("%s · %d media %s", torrents[D.hash].name or "Torrent", #rows, #rows == 1 and "file" or "files")
    elseif #rows == 0 then
      status = "Paste a magnet:? link or local .torrent path above to stream"
    else
      status = string.format("%d %s", #rows, #rows == 1 and "torrent" or "torrents")
    end
  end
  send_dialog({
    rows = rows,
    busy = false,
    actions = actions,
    detail = dialog_detail(),
    status = status,
    primary = D.mode == "files" and "Play" or "Open",
    secondary = D.mode == "files" and "Queue" or "Play first",
  })
end

local function open_dialog(hash)
  if hash and torrents[hash] then
    D.mode, D.hash, D.sel = "files", hash, 1
  else
    D.mode, D.hash, D.sel = "torrents", nil, #torrent_order > 0 and 1 or nil
  end
  D.open = true
  send_dialog({
    open = true,
    title = NAME,
    placeholder = "Paste a magnet:? link or local .torrent file path",
    search_label = "Stream",
    query = D.query,
    primary = D.mode == "files" and "Play" or "Open",
    secondary = D.mode == "files" and "Queue" or "Play first",
    rows = {},
  })
  refresh_dialog()
end

-- Core open / control actions

local open_source
open_source = function(kind, target, source_url, done)
  if kind == "torrent" and not utils.file_info(target) then
    toast("Torrent file not found: " .. target, 5)
    return
  end

  local label = kind == "magnet" and (magnet_name(target) or "magnet link") or (target:match("([^/\\]+)$") or target)
  if not source_url then
    toast("Torrent: loading " .. label .. "…", 4)
    if D.open then
      send_dialog({ busy = true, query = target, status = "Resolving " .. label .. "…" })
    end
  end

  ensure_server(function(ok, err)
    if not ok then
      if done then done() end
      toast("Torrent Streaming: " .. tostring(err), 6)
      if D.open then refresh_dialog("Error: " .. tostring(err)) end
      return
    end
    local body = kind == "magnet" and { raw = target } or { file = target }
    api_request("POST", "/torrents?overwrite=true", body, function(res, _, aerr)
      if done then done() end
      if not res or type(res.details) ~= "table" then
        toast("Torrent add failed: " .. tostring(aerr or "unknown error"), 6)
        if D.open then refresh_dialog("Failed: " .. tostring(aerr or "unknown error")) end
        return
      end
      local t = register_torrent(res.details, kind, source_url or target, true)
      if not t then return end
      report_torrent(t)
      ensure_polling()
      poll_once()

      if #t.media == 0 then
        toast("Torrent added, but no playable video/audio files were found", 5)
        if D.open then open_dialog(t.info_hash) end
        return
      end

      if #t.media == 1 then
        -- Single playable file: start streaming immediately.
        if #t.files > 1 then
          api_request("POST", "/torrents/" .. t.info_hash .. "/update_only_files",
            { json = { only_files = { t.media[1].idx } } }, function() end, 5)
        end
        play_files(t, { t.media[1] }, "replace")
        if D.open then
          D.open = false
          mp.commandv("script-message", "vivi-dialog-close", ID)
        end
      elseif play_all_mode() or not has_panel() then
        -- Multi-file: playlist mode (or plain mpv fallback without Vivi dialog).
        toast(string.format("Streaming %d files from %s", #t.media, t.name or "torrent"), 4)
        play_files(t, t.media, "replace")
      else
        -- Multi-file in Vivi: open native file picker dialog.
        open_dialog(t.info_hash)
      end
    end, 60)
  end)
end

-- Downloaded .torrent files are temporary; the original URL is kept for retries.
local remote_files = {}
local remote_seq = 0

local function open_torrent(raw_input, opts)
  opts = opts or {}
  local kind, target = classify_input(raw_input)
  -- Vivi also routes extensionless URLs here when the server sends
  -- application/x-bittorrent. Only an explicit Torrent Streaming request does this.
  if not kind and opts.allow_http then
    local raw = strip_quotes(raw_input)
    if raw:lower():match("^https?://.") then kind, target = "remote", raw end
  end
  if not kind then
    toast("Torrent Streaming: " .. tostring(target), 5)
    return
  end
  if kind ~= "remote" then return open_source(kind, target) end

  local function fail(err)
    toast("Torrent download failed: " .. tostring(err), 6)
    if D.open then refresh_dialog("Error: " .. tostring(err)) end
  end
  local path = target:gsub("[?#].*$", "")
  local label = url_decode(path:match("([^/]+)$") or target)
  toast("Torrent: downloading " .. label .. "…", 4)
  if D.open then
    send_dialog({ busy = true, query = target, status = "Downloading " .. label .. "…" })
  end
  local dir = DATA .. SEP .. "remote"
  mkdir(dir, function(ok)
    if not ok then return fail("could not create " .. dir) end
    local file
    repeat
      remote_seq = remote_seq + 1
      file = dir .. SEP .. string.format("%d-%d-%d.torrent", os.time(), remote_seq, math.random(100000, 999999))
    until not utils.file_info(file)
    remote_files[file] = true
    local function cleanup()
      os.remove(file)
      remote_files[file] = nil
    end
    run({ "curl", "-q", "-fsSL", "--proto", "=http,https", "--proto-redir", "=http,https",
          "--connect-timeout", "10", "--max-time", "30", "--max-filesize", "10485760",
          "-o", file, target }, function(res)
      local err, data = nil, nil
      if res.status ~= 0 then
        err = trim(res.stderr or "")
        if err == "" then err = "curl error" end
      else
        local f = io.open(file, "rb")
        if f then
          data = f:read(10485761)
          f:close()
        end
        if not data or #data > 10485760 then
          err = "missing torrent file or file larger than 10 MB"
        elseif data:sub(1, 1) ~= "d" or data:sub(-1) ~= "e" or not data:find("4:info", 1, true) then
          err = "the URL did not return a .torrent file"
        end
      end
      if err then
        cleanup()
        return fail(err)
      end
      open_source("torrent", file, target, cleanup)
    end)
  end)
end

local function delete_torrent(hash, keep_files, cb)
  local t = torrents[hash]
  if not t then if cb then cb(false) end return end
  local endpoint = keep_files and "forget" or "delete"
  api_request("POST", "/torrents/" .. hash .. "/" .. endpoint, nil, function(res, _, err)
    if err then
      toast("Torrent " .. endpoint .. " failed: " .. tostring(err), 5)
      if cb then cb(false) end
      return
    end
    t.removed = true
    t.cancelled = true
    if active_stream_hash == hash then
      active_stream_hash = nil
      update_indicator(nil)
    end
    unreport_torrent(hash)
    if D.open then
      if D.mode == "files" and D.hash == hash then
        D.mode, D.hash, D.sel = "torrents", nil, nil
      end
      refresh_dialog()
    end
    if cb then cb(true) end
  end, 15)
end

local function job_pause(hash)
  local t = torrents[hash]
  if not t or not server_ready then return end
  api_request("POST", "/torrents/" .. hash .. "/pause", nil, function(_, _, err)
    if err then return toast("Pause failed: " .. tostring(err), 4) end
    t.stats = t.stats or {}
    t.stats.state = "paused"
    report_torrent(t)
  end, 10)
end

local function job_resume(hash)
  local t = torrents[hash]
  if not t or not server_ready then return end
  api_request("POST", "/torrents/" .. hash .. "/start", nil, function(_, _, err)
    if err then return toast("Resume failed: " .. tostring(err), 4) end
    t.stats = t.stats or {}
    t.stats.state = "live"
    report_torrent(t)
    ensure_polling()
    poll_once()
  end, 10)
end

local function job_cancel(hash)
  delete_torrent(hash, not delete_on_exit())
end

local function job_discard(hash)
  delete_torrent(hash, false)
end

local function job_retry(hash)
  local t = torrents[hash]
  if not t then return end
  if t.source_val then
    open_torrent(t.source_val, { allow_http = true })
  else
    job_resume(hash)
  end
end

local function clear_cache()
  ensure_server(function(ok, err)
    if not ok then return toast("Torrent Streaming: " .. tostring(err), 5) end
    api_request("GET", "/torrents", nil, function(j)
      local list = type(j) == "table" and type(j.torrents) == "table" and j.torrents or {}
      if #list == 0 then return toast("Torrent cache is already empty", 3) end
      local i, deleted = 0, 0
      local function nxt()
        i = i + 1
        local item = list[i]
        if not item then
          torrents, torrent_order = {}, {}
          active_stream_hash = nil
          update_indicator(nil)
          toast(string.format("Deleted %d %s and cached files", deleted, deleted == 1 and "torrent" or "torrents"), 4)
          if D.open then D.mode, D.hash, D.sel = "torrents", nil, nil refresh_dialog() end
          return
        end
        local h = tostring(item.info_hash or item.id)
        api_request("POST", "/torrents/" .. h .. "/delete", nil, function(r)
          if r then deleted = deleted + 1 end
          unreport_torrent(h)
          nxt()
        end, 15)
      end
      nxt()
    end, 10)
  end)
end

-- Clipboard reading (cross-platform)

local function read_clipboard(cb)
  local cmds
  if windows then
    cmds = { { "powershell", "-NoProfile", "-Command", "Get-Clipboard" } }
  else
    cmds = {
      { "wl-paste", "-n" },
      { "xclip", "-o", "-selection", "clipboard" },
      { "xsel", "-ob" },
      { "pbpaste" },
    }
  end
  local i = 0
  local function nxt()
    i = i + 1
    if not cmds[i] then return cb(nil) end
    run(cmds[i], function(r)
      local s = r.status == 0 and trim(r.stdout or "") or ""
      if s ~= "" then cb(s) else nxt() end
    end)
  end
  nxt()
end

local function open_clipboard()
  read_clipboard(function(txt)
    if not txt then
      return toast("Clipboard is empty (or no clipboard tool found)", 4)
    end
    local kind = classify_input(txt)
    if not kind then
      return toast("Clipboard does not contain a magnet:? link or .torrent path", 4)
    end
    open_torrent(txt)
  end)
end

local function show_downloads()
  if has_panel() then
    mp.commandv("script-message", "vivi-downloads-show")
    return
  end
  local lines = {}
  for _, h in ipairs(torrent_order) do
    local t = torrents[h]
    if t and not t.removed then
      local r = panel_row(t, t.stats)
      lines[#lines + 1] = string.format("%s — %s (%d%%)", r.title, r.state, math.floor((r.progress or 0) * 100 + 0.5))
    end
  end
  toast(#lines > 0 and table.concat(lines, "\n") or "No active torrents", 6)
end

local function open_folder()
  local dir = download_folder()
  mkdir(dir, function()
    if windows then run({ "explorer", dir }, function() end)
    else
      run({ "xdg-open", dir }, function(r)
        if r.status ~= 0 then run({ "open", dir }, function() end) end
      end)
    end
  end)
end

local function show_info()
  local bin_txt = rqbit_bin and (rqbit_bin.kind .. " rqbit " .. rqbit_bin.version .. " (" .. rqbit_bin.path .. ")") or "not resolved yet"
  local srv_txt = server_ready and ("running on " .. base_url()) or "stopped (starts on first torrent)"
  toast("rqbit: " .. bin_txt .. "\nServer: " .. srv_txt .. "\nFolder: " .. download_folder(), 6)
end

-- vivi-ui dialog event handler

local function on_ui(json)
  local e = utils.parse_json(json or "")
  if type(e) ~= "table" then return end
  local ev, args = tostring(e.event or ""), e.args or {}
  local function idx_arg()
    local n = tonumber(args[1])
    if n and n >= 0 then return math.floor(n) + 1 end
  end

  if ev == "close" then
    D.open = false
  elseif ev == "indicator" then
    show_downloads()
  elseif ev == "search" then
    D.query = trim(e.query)
    if D.query ~= "" then open_torrent(D.query, { allow_http = true }) end
  elseif ev == "select" then
    local i = idx_arg()
    D.sel = (i and D.rows[i]) and i or nil
    send_dialog({ detail = dialog_detail() })
  elseif ev == "primary" then
    local i = idx_arg() or D.sel
    local item = i and D.rows[i]
    if not item then return end
    if D.mode == "files" then
      local t = torrents[D.hash]
      if t then
        play_files(t, { item }, "replace")
        D.open = false
        mp.commandv("script-message", "vivi-dialog-close", ID)
      end
    else
      open_dialog(item.info_hash)
    end
  elseif ev == "secondary" then
    local i = idx_arg() or D.sel
    local item = i and D.rows[i]
    if not item then return end
    if D.mode == "files" then
      local t = torrents[D.hash]
      if t then
        play_files(t, { item }, "append-play")
        toast("Queued “" .. item.short .. "”", 2)
      end
    else
      if item.media and #item.media > 0 then
        play_files(item, { item.media[1] }, "replace")
        D.open = false
        mp.commandv("script-message", "vivi-dialog-close", ID)
      end
    end
  elseif ev:sub(1, 4) == "act:" then
    local a = ev:sub(5)
    if a == "‹ Torrents" then
      D.mode, D.hash, D.sel = "torrents", nil, #torrent_order > 0 and 1 or nil
      refresh_dialog()
    elseif a == "Queue all" and D.mode == "files" and D.hash and torrents[D.hash] then
      local t = torrents[D.hash]
      if #t.media > 0 then
        play_files(t, t.media, "replace")
        toast(string.format("Playing %d files from %s", #t.media, t.name or "torrent"), 3)
        D.open = false
        mp.commandv("script-message", "vivi-dialog-close", ID)
      end
    elseif a == "Paste clipboard" then
      open_clipboard()
    elseif a == "Delete torrent" then
      local h = D.mode == "files" and D.hash or (D.sel and D.rows[D.sel] and D.rows[D.sel].info_hash)
      if h then delete_torrent(h, false) else toast("Select a torrent first", 3) end
    end
  end
end

-- mpv hooks, events & script messages

local function resume_local_stream(url, hash, file_idx)
  toast("Starting torrent engine…", 4)
  ensure_server(function(ok, err)
    if not ok then
      toast("Torrent Streaming: " .. tostring(err), 6)
      return
    end
    api_request("GET", "/torrents/" .. hash, nil, function(details)
      if type(details) == "table" and details.info_hash then
        local t = register_torrent(details, "resume", url, false)
        for _, f in ipairs(t.media) do
          if f.idx == file_idx then
            play_files(t, { f }, "replace")
            return
          end
        end
        if #t.media > 0 then
          play_files(t, { t.media[1] }, "replace")
          return
        end
      end
      -- Fallback: let mpv open the URL directly now that rqbit is up.
      loadfile(url, nil, "replace")
    end, 10)
  end)
end

mp.add_hook("on_load", 50, function()
  local url = mp.get_property("stream-open-filename", "")
  local kind, target = classify_input(url)
  if kind then
    mp.msg.info("intercepted " .. kind .. ": " .. target)
    -- Abort raw mpv open cleanly and resolve asynchronously through rqbit so
    -- magnet metadata lookup never freezes mpv's demuxer thread.
    mp.set_property("stream-open-filename", "null://")
    mp.add_timeout(0, function() open_torrent(target, { from_hook = true }) end)
    return
  end
  local hash, file_idx = parse_local_stream_url(url)
  if hash and not server_ready then
    mp.msg.info("starting rqbit before resuming local torrent stream " .. hash)
    mp.set_property("stream-open-filename", "null://")
    mp.add_timeout(0, function() resume_local_stream(url, hash, file_idx) end)
  end
end)

mp.observe_property("path", "string", function(_, p)
  local base = base_url() .. "/torrents/"
  if type(p) == "string" and p:sub(1, #base) == base then
    local h = p:sub(#base + 1):match("^([^/]+)/stream/")
    if h and torrents[h] then
      active_stream_hash = h
      update_indicator(torrents[h])
      return
    end
  end
  if active_stream_hash then
    active_stream_hash = nil
    update_indicator(nil)
  end
end)

local function snap_cfg()
  return {
    port = valid_port(o.port),
    disable_dht = truthy(o.disable_dht),
    dl = math.floor(tonumber(o.download_limit_kbps) or 0),
    ul = math.floor(tonumber(o.upload_limit_kbps) or 0),
    folder = download_folder(),
    src = trim(o.rqbit_source),
  }
end

options.read_options(o, ID, function()
  local cur = snap_cfg()
  if cur.src ~= last_cfg.src then rqbit_bin = nil end
  if server_job and (cur.port ~= last_cfg.port or cur.disable_dht ~= last_cfg.disable_dht
      or cur.dl ~= last_cfg.dl or cur.ul ~= last_cfg.ul or cur.folder ~= last_cfg.folder) then
    mp.msg.info("rqbit settings changed; stopping server (will restart on next torrent)")
    stop_server(false)
  end
  last_cfg = cur
end)
last_cfg = snap_cfg()

mp.register_script_message("open", function(arg) open_torrent(arg and arg ~= "" and arg or o.source_input, { allow_http = true }) end)
mp.register_script_message("open-clipboard", open_clipboard)
mp.register_script_message("open-dialog", function() open_dialog(nil) end)
mp.register_script_message("show", show_downloads)
mp.register_script_message("clear-cache", clear_cache)
mp.register_script_message("open-folder", open_folder)
mp.register_script_message("info", show_info)
mp.register_script_message("pick-folder", function()
  mp.commandv("script-message", "vivi-pick-folder", ID, "folder")
end)
mp.register_script_message("folder-picked", function(p)
  o.folder = p
  toast("Torrents download to " .. p, 3)
end)
mp.register_script_message("download-pause", job_pause)
mp.register_script_message("download-resume", job_resume)
mp.register_script_message("download-cancel", job_cancel)
mp.register_script_message("download-discard", job_discard)
mp.register_script_message("download-retry", job_retry)
mp.register_script_message("vivi-ui", on_ui)

-- Newer Vivi registers the manifest's palette.command shortcuts app-wide, including
-- user rebindings. Older Vivi and plain mpv keep the original mpv key bindings.
local host_features = " " .. tostring(mp.get_property_native("user-data/vivi/host-features") or "") .. " "
if not host_features:find(" plugin-shortcuts ", 1, true) then
  mp.add_key_binding("Alt+t", "torrent-open-clipboard", open_clipboard)
  mp.add_key_binding("Alt+T", "torrent-show-downloads", show_downloads)
end

mp.register_event("shutdown", function()
  for file in pairs(remote_files) do os.remove(file) end
  stop_server(true)
end)

if VIVI_TEST then
  return {
    o = o,
    is_magnet = is_magnet,
    is_torrent_file = is_torrent_file,
    classify_input = classify_input,
    magnet_name = magnet_name,
    media_kind = media_kind,
    natural_less = natural_less,
    select_media_files = select_media_files,
    valid_port = valid_port,
    delete_on_exit = delete_on_exit,
    play_all_mode = play_all_mode,
    server_args = server_args,
    stream_url = stream_url,
    parse_local_stream_url = parse_local_stream_url,
    panel_row = panel_row,
    register_torrent = register_torrent,
    report_torrent = report_torrent,
    torrents = torrents,
    torrent_order = torrent_order,
    human = human,
    on_ui = on_ui,
    open_dialog = open_dialog,
    show_downloads = show_downloads,
    D = D,
  }
end
