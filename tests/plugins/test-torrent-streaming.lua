local T = dofile("tests/plugins/stub.lua")
local P = T.load("plugins/torrent-streaming/torrent-streaming.lua")

-- Input classification
local mag = "magnet:?xt=urn:btih:a201e58e4a72a6782e40b28252aeaee93c3dc187&dn=Big+Buck+Bunny"
T.eq(P.is_magnet(mag), true, "valid magnet")
T.eq(P.is_magnet("magnet:?dn=nohash"), false, "magnet without xt rejected")
T.eq(P.is_magnet("https://example.org/a.torrent"), false, "http url not magnet")
T.eq(P.magnet_name(mag), "Big Buck Bunny", "magnet display name")

T.eq(P.is_torrent_file("/tmp/movie.torrent"), true, "local torrent")
T.eq(P.is_torrent_file("file:///tmp/my%20movie.TORRENT"), true, "file:// torrent")
T.eq(P.is_torrent_file("https://example.org/a.torrent"), false, "http torrent rejected")

local k, v = P.classify_input('  "' .. mag .. '"  ')
T.eq(k, "magnet", "classify quoted magnet")
T.eq(v, mag, "unquoted magnet")

k, v = P.classify_input("/home/user/magnet:?xt=urn:btih:a201e58e4a72a6782e40b28252aeaee93c3dc187&dn=Big+Buck+Bunny")
T.eq(k, "magnet", "classify magnet prefixed with working directory")
T.eq(v, mag, "directory prefix stripped from magnet")
k = P.classify_input("/home/user/notes-magnet:?x")
T.eq(k, nil, "magnet not at a path boundary ignored")

k, v = P.classify_input("file:///tmp/My%20Show.torrent")
T.eq(k, "torrent", "classify file:// torrent")
T.eq(v, "/tmp/My Show.torrent", "decoded torrent path")

k = P.classify_input("not a torrent")
T.eq(k, nil, "reject invalid input")

-- Media selection & natural sort
T.eq(P.media_kind("ep01.MKV"), "video", "mkv is video")
T.eq(P.media_kind("track.flac"), "audio", "flac is audio")
T.eq(P.media_kind("README.txt"), nil, "txt ignored")
T.eq(P.natural_less("Show S01E2.mkv", "Show S01E10.mkv"), true, "natural sort 2 < 10")

local files = P.select_media_files({
  { name = "README.txt", length = 100, components = { "README.txt" } },
  { name = "ep10.mkv", length = 500, components = { "ep10.mkv" } },
  { name = "soundtrack.mp3", length = 200, components = { "soundtrack.mp3" } },
  { name = "ep2.mkv", length = 400, components = { "ep2.mkv" } },
})
T.eq(#files, 3, "only media files kept")
T.eq(files[1].name, "ep2.mkv", "video first, natural order #1")
T.eq(files[1].idx, 3, "0-based rqbit index preserved for ep2")
T.eq(files[2].name, "ep10.mkv", "natural order #2")
T.eq(files[2].idx, 1, "0-based rqbit index preserved for ep10")
T.eq(files[3].name, "soundtrack.mp3", "audio after video")
T.eq(files[3].idx, 2, "0-based rqbit index preserved for audio")

-- Port & server args (strictly 127.0.0.1)
T.eq(P.valid_port("3039"), 3039, "default port")
T.eq(P.valid_port("80"), 3039, "privileged port falls back")
T.eq(P.valid_port("99999"), 3039, "out of range port falls back")
T.eq(P.valid_port("18444"), 18444, "custom valid port")

P.o.port = "4141"
P.o.disable_dht = true
P.o.download_limit_kbps = "2500"
P.o.upload_limit_kbps = "500"
local args, port = P.server_args("/usr/bin/rqbit")
T.eq(port, 4141, "server_args port")
local joined = table.concat(args, " ")
T.ok(joined:find("--http-api-listen-addr 127.0.0.1:4141", 1, true), "bound strictly to 127.0.0.1")
T.ok(not joined:find("0.0.0.0", 1, true), "never binds 0.0.0.0")
T.ok(joined:find("--disable-dht", 1, true), "disable-dht flag")
T.ok(joined:find("--ratelimit-download 2560000", 1, true), "download limit bytes/s")
T.ok(joined:find("--ratelimit-upload 512000", 1, true), "upload limit bytes/s")
T.ok(joined:find("server start --persistence-location", 1, true), "persistence enabled")

-- Cleanup policy defaults to keep
T.eq(P.delete_on_exit(), false, "default cleanup policy keeps files")
P.o.cleanup_policy = "Delete on exit"
T.eq(P.delete_on_exit(), true, "delete on exit recognized")
P.o.cleanup_policy = "Keep files (resume later)"

-- Stream URL & Downloads panel reporting
P.o.port = "3039"
T.eq(P.stream_url("abc123", 2), "http://127.0.0.1:3039/torrents/abc123/stream/2", "stream url")
local sh, si = P.parse_local_stream_url("http://127.0.0.1:3039/torrents/abc123/stream/2")
T.eq(sh, "abc123", "parse local stream url hash")
T.eq(si, 2, "parse local stream url index")
T.eq(P.parse_local_stream_url("http://127.0.0.1:9999/torrents/abc123/stream/2"), nil, "ignore other port")
T.eq(P.parse_local_stream_url("https://example.org/torrents/abc123/stream/2"), nil, "ignore non-loopback")

local t = P.register_torrent({
  id = 0,
  info_hash = "deadbeef01",
  name = "SampleShow",
  output_folder = "/tmp/torrents/SampleShow",
  files = {
    { name = "ep01.mkv", length = 1000, components = { "ep01.mkv" } },
    { name = "ep02.mkv", length = 2000, components = { "ep02.mkv" } },
  },
}, "magnet", mag, true)
T.eq(t.name, "SampleShow", "registered name")
T.eq(#t.media, 2, "two media files")

local r = P.panel_row(t, {
  state = "live",
  progress_bytes = 1500,
  total_bytes = 3000,
  finished = false,
  live = {
    download_speed = { mbps = 2.0 },
    snapshot = { peer_stats = { live = 8, live_seeders = 3 } },
    time_remaining = { duration = { secs = 45 } },
  },
})
T.eq(r.state, "active", "active state")
T.eq(r.progress, 0.5, "50% progress")
T.eq(r.speed, 2 * 1024 * 1024, "speed in bytes/s")
T.eq(r.eta, 45, "eta seconds")
T.eq(r.subtitle, "Torrent · 8 peers (3 seeds)", "peers & seeds subtitle")
T.eq(r.can_pause, true, "can pause")
T.eq(r.can_discard, true, "can discard")

local r_done = P.panel_row(t, { state = "live", progress_bytes = 3000, total_bytes = 3000, finished = true })
T.eq(r_done.state, "done", "done state")
T.eq(r_done.progress, 1, "100% progress")

-- vivi-download broadcast when Downloads panel is present
T.props["user-data/vivi/downloads"] = "1"
T.calls = {}
P.report_torrent(t)
T.eq(T.calls[1] and T.calls[1][2], "vivi-download", "vivi-download sent")
T.eq(T.calls[1] and T.calls[1][3], "torrent-streaming", "plugin id")
T.eq(T.calls[1] and T.calls[1][4], "deadbeef01", "info_hash job id")

-- Multi-file dialog opens and plays selected file
T.calls = {}
P.open_dialog("deadbeef01")
T.eq(P.D.open, true, "dialog open")
T.eq(P.D.mode, "files", "files mode")
T.eq(#P.D.rows, 2, "two file rows")
P.on_ui('{"event":"primary","args":["1"]}')
T.eq(P.D.open, false, "dialog closes after primary play")
local found_load = false
for _, c in ipairs(T.calls) do
  if type(c) == "table" and c[1] == "loadfile" and tostring(c[2]):find("/torrents/deadbeef01/stream/1", 1, true) then
    found_load = true
  end
end
T.ok(found_load, "primary played ep02 (idx 1)")

-- show_downloads opens panel in Vivi
T.calls = {}
P.show_downloads()
T.eq(T.calls[1] and T.calls[1][2], "vivi-downloads-show", "vivi-downloads-show called")

-- on_load hook intercepts magnet: and .torrent, leaves http:// alone
T.props["stream-open-filename"] = "https://example.org/video.mp4"
T.hooks["on_load"]()
T.eq(T.props["stream-open-filename"], "https://example.org/video.mp4", "http url untouched by on_load")

T.props["stream-open-filename"] = mag
T.hooks["on_load"]()
T.eq(T.props["stream-open-filename"], "null://", "magnet intercepted by on_load")

T.props["stream-open-filename"] = "/tmp/film.torrent"
T.hooks["on_load"]()
T.eq(T.props["stream-open-filename"], "null://", "local .torrent intercepted by on_load")

-- Remote torrent URLs (#146)
k, v = P.classify_input("  HTTPS://example.org/a/Sintel.TORRENT?token=1#file  ")
T.eq(k, "remote", "classify remote torrent")
T.eq(v, "HTTPS://example.org/a/Sintel.TORRENT?token=1#file", "remote URL preserved")
k = P.classify_input("https://example.org/video.mp4?name=a.torrent")
T.eq(k, nil, "query parameter does not make a video a torrent")

T.props["stream-open-filename"] = "https://example.org/a.torrent"
T.hooks["on_load"]()
T.eq(T.props["stream-open-filename"], "null://", "remote .torrent intercepted by on_load")

local torrent_data = "d4:infod4:name5:Sintelee"
local pending_files, posted = {}, 0
local download_status, download_data = 0, torrent_data
T.set_async(function(cmd, cb)
  local a = cmd.args
  if a[1] == "mkdir" or a[1] == "cmd" then
    os.execute('mkdir -p "' .. a[#a] .. '"')
  elseif a[1] == "curl" then
    local out = nil
    for i, x in ipairs(a) do if x == "-o" then out = a[i + 1] end end
    if out then
      local f = assert(io.open(out, "wb"))
      f:write(download_data)
      f:close()
      pending_files[#pending_files + 1] = out
      cb(true, { status = download_status, stdout = "", stderr = download_status ~= 0 and "curl: (22) HTTP 404" or "" })
      return
    end
    local last = a[#a]
    if last == "http://127.0.0.1:3039/" then
      cb(true, { status = 0, stdout = '{"server":"rqbit"}\n200', stderr = "" })
      return
    end
    if last == "http://127.0.0.1:3039/torrents?overwrite=true" then
      posted = posted + 1
      local file = nil
      for i, x in ipairs(a) do if x == "--data-binary" then file = a[i + 1]:sub(2) end end
      local f = file and io.open(file, "rb")
      T.ok(f ~= nil, "downloaded torrent exists when sent to rqbit")
      if f then
        T.eq(f:read("*a"), torrent_data, "torrent bytes sent to rqbit")
        f:close()
      end
      cb(true, { status = 0, stdout = T.json_encode({ details = {
        id = 0, info_hash = "remote" .. posted, name = "Sintel", files = {}
      } }) .. "\n200", stderr = "" })
      return
    end
  end
  cb(true, { status = 0, stdout = "", stderr = "" })
end)

local function gone()
  for _, f in ipairs(pending_files) do
    local h = io.open(f, "rb")
    if h then h:close(); return false end
  end
  return true
end
T.messages["open"]("https://example.org/sintel.torrent?token=1")
T.eq(posted, 1, "remote torrent sent to rqbit")
T.eq(P.torrents.remote1 and P.torrents.remote1.source_val, "https://example.org/sintel.torrent?token=1", "original URL kept for retry")
T.ok(gone(), "downloaded torrent removed after upload")
T.messages["open"]("http://example.org/download?id=2")
T.eq(posted, 2, "explicit extensionless URL accepted")

download_data = "<html>not a torrent</html>"
T.messages["open"]("https://example.org/bad.torrent")
T.eq(posted, 2, "HTML response not sent to rqbit")
T.ok(gone(), "invalid download removed")

download_status, download_data = 22, ""
T.messages["open"]("https://example.org/missing.torrent")
T.eq(posted, 2, "failed download not sent to rqbit")
T.ok(gone(), "failed download removed")
T.set_async(nil)

-- App-wide shortcuts (#147)
T.ok(T.bindings["Alt+t"] ~= nil, "legacy clipboard binding without host support")
T.ok(T.bindings["Alt+T"] ~= nil, "legacy show binding without host support")
T.load("plugins/torrent-streaming/torrent-streaming.lua", {}, {
  ["user-data/vivi/host-features"] = "dialog contributions plugin-shortcuts"
})
T.eq(T.bindings["Alt+t"], nil, "host handles clipboard shortcut")
T.eq(T.bindings["Alt+T"], nil, "host handles show shortcut")
T.ok(T.messages["open-clipboard"] ~= nil and T.messages["show"] ~= nil, "host shortcut commands registered")

T.done("torrent-streaming")
