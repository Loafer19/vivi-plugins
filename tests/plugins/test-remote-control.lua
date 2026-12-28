local T = dofile("tests/plugins/stub.lua")
local P = T.load("plugins/remote-control/remote-control.lua", { pkgdir = "/pkg" })
T.eq(P.valid_port("8765"), 8765, "port")
T.eq(P.valid_port(" 9000 "), 9000, "port with spaces")
T.eq(P.valid_port("80"), nil, "privileged port")
T.eq(P.valid_port("70000"), nil, "port too big")
T.eq(P.valid_port("87a"), nil, "port not a number")
T.eq(P.clean_pin(" 12 34 "), "1234", "pin spaces")
T.eq(P.clean_pin("123"), nil, "pin too short")
T.ok(P.random_pin():match("^%d%d%d%d%d%d$"), "random pin")
T.eq(P.truthy("true"), true, "lan only on")
T.eq(P.truthy("false"), false, "lan only off")
local a, stdin = P.helper_args("/pkg/bin/vivi-remote", "/tmp/s", 8765, "1234", false)
T.eq(table.concat(a, " "), "/pkg/bin/vivi-remote --ipc /tmp/s --port 8765 --lan-only no --pin-stdin", "helper args")
T.eq(stdin, "1234\n", "PIN on stdin, not in the command line")
local w, wstdin = P.helper_args("C:\\p\\vivi-remote.exe", "\\\\.\\pipe\\x", 8765, "1234", true, true)
T.eq(w[#w - 1] .. " " .. w[#w], "--pin 1234", "Windows: PIN as an argument")
T.eq(wstdin, nil, "Windows: no stdin data")

-- First start without a PIN: one is made, saved with vivi-setting, the helper started.
P.start()
local saved, spawned
for _, c in ipairs(T.calls) do
  if c[1] == "script-message" and c[2] == "vivi-setting" then saved = c end
  if c.name == "subprocess" then spawned = c end
end
T.ok(saved and saved[3] == "remote-control" and saved[4] == "pin" and saved[5]:match("^%d+$"), "pin saved")
T.ok(spawned, "helper started")
T.eq(spawned.args[1], "/pkg/bin/vivi-remote", "helper path")
T.eq(spawned.args[#spawned.args - 1], "yes", "LAN only by default")
T.ok(spawned.stdin_data and spawned.stdin_data:match("^%d%d%d%d%d%d\n$"), "PIN fed on stdin")
for _, x in ipairs(spawned.args) do T.ok(x ~= saved[5], "PIN not in the command line") end

-- Show QR code: vivi-qr with the pairing link from the helper (helper still running).
local mp = package.loaded["mp"]
mp.command_native_async = function(t) T.calls[#T.calls + 1] = t return { job = 1 } end
mp.abort_async_command = function() end
P.start()
T.calls = {}
T.props["user-data/remote/url"] = "http://192.168.1.5:8765 · PIN 123456"
T.props["user-data/remote/pair"] = "http://192.168.1.5:8765/#pin=123456"
P.show_address()
local qr
for _, c in ipairs(T.calls) do
  if c[1] == "script-message" and c[2] == "vivi-qr" then qr = c end
end
T.ok(qr, "vivi-qr sent")
T.eq(qr[4], "http://192.168.1.5:8765/#pin=123456", "QR carries the pairing link")
T.ok(qr[5]:find("enter PIN 123456", 1, true), "caption has the PIN")
local toasted = false
for _, c in ipairs(T.calls) do if c[2] == "vivi-toast" then toasted = true end end
T.ok(toasted, "older Vivi (no QR dialog markers): address toast too")
-- Vivi 0.11.0+ (vivi-sub-offsets script-opt) or later (user-data/vivi/shuffle): no toast.
for _, mark in ipairs({ "opts", "shuffle" }) do
  T.props["script-opts"] = mark == "opts" and { ["vivi-sub-offsets"] = "1" } or {}
  T.props["user-data/vivi/shuffle"] = mark == "shuffle" and "no" or nil
  T.calls = {}
  P.show_address()
  local t, q = false, false
  for _, c in ipairs(T.calls) do
    if c[2] == "vivi-toast" then t = true end
    if c[2] == "vivi-qr" then q = true end
  end
  T.ok(q and not t, "QR dialog without the extra toast (" .. mark .. ")")
end
T.props["script-opts"] = nil
T.props["user-data/vivi/shuffle"] = nil

-- A too short PIN is replaced.
P.o.pin = "12"
T.calls = {}
P.start()
local np
for _, c in ipairs(T.calls) do
  if c[2] == "vivi-setting" then np = c[5] end
end
T.ok(np and #np == 6, "short pin replaced")
-- Secrets file (Vivi 0.13+): reads PIN from plugin-data/remote-control/vivi-secrets.json
local sdir = (os.getenv("XDG_DATA_HOME") or "/tmp") .. "/vivi/plugin-data/remote-control"
os.execute("mkdir -p '" .. sdir .. "'")
local sfile = sdir .. "/vivi-secrets.json"
local fh = assert(io.open(sfile, "w"))
fh:write('{"pin":"654321"}')
fh:close()
P.o.pin = ""
P.o.secrets = "1:" .. sfile
T.ok(P.read_secrets(), "read_secrets reads vivi-secrets.json")
T.eq(P.o.pin, "654321", "PIN loaded from secrets file")
-- Unexpected secrets file path is rejected.
P.o.pin = "111111"
P.o.secrets = "2:/tmp/not-allowed.json"
T.ok(not P.read_secrets(), "unexpected secrets path rejected")
T.eq(P.o.pin, "111111", "PIN unchanged when secrets path rejected")
os.remove(sfile)

-- random_pin tolerates empty/non-numeric pid
T.props["pid"] = ""
T.ok(P.random_pin():match("^%d%d%d%d%d%d$"), "random_pin with empty pid")
T.props["pid"] = nil

T.done("remote-control")
