-- voice-prompt: hold a hotkey to record, release to transcribe + send to opencode.
--
-- Trigger options (pick one in init.lua):
--   M.startHoldMode()     -- hold right-Option to record, release to send (default)
--   M.startToggleMode()   -- press cmd+shift+space to start, again to stop
--
-- Pipeline lives in ~/.local/share/voice-prompt/pipeline.sh and reads env vars
-- LLM_ENDPOINT and LLM_API_KEY (set them in ~/.hammerspoon/voice-prompt-env.lua).

local M = {}

-- ----------------------------------------------------------------
-- config
-- ----------------------------------------------------------------
local PIPELINE     = os.getenv("HOME") .. "/.local/share/voice-prompt/pipeline.sh"
local SOX          = "/opt/homebrew/bin/sox"        -- adjust if installed elsewhere
local SAMPLE_RATE  = "16000"
local CHANNELS     = "1"
local BIT_DEPTH    = "16"
local MIN_HOLD_MS  = 250  -- ignore taps shorter than this; sox needs ~200ms warmup

-- ----------------------------------------------------------------
-- state
-- ----------------------------------------------------------------
local soxTask        = nil
local soxWav         = nil    -- path of the WAV the *current* sox is writing
local soxStartedAt   = nil    -- hs.timer.absoluteTime when sox started
local recording      = false
local pipelineTask   = nil
local recordingAlert = nil

-- env vars passed through to the pipeline. Populated from voice-prompt-env.lua.
M.env = {}

-- ----------------------------------------------------------------
-- helpers
-- ----------------------------------------------------------------
local function notify(title, msg)
  hs.notify.new({ title = title, informativeText = msg, withdrawAfter = 4 }):send()
end

local function showRecordingHud()
  if recordingAlert then return end
  recordingAlert = hs.alert.show("🎙 recording... (release to send)", {
    textSize = 18,
    radius = 10,
    fadeInDuration = 0.05,
    fadeOutDuration = 0.05,
  }, hs.screen.mainScreen(), 99999)
end

local function hideRecordingHud()
  if recordingAlert then
    hs.alert.closeSpecific(recordingAlert, 0.05)
    recordingAlert = nil
  end
end

local function envForPipeline()
  -- hs.task:setEnvironment() expects a dict-shaped table { KEY = "value" }, not
  -- a list of "KEY=value" strings. Build a minimal env: HOME + PATH + our overrides.
  local env = {
    HOME = os.getenv("HOME") or "",
    USER = os.getenv("USER") or "",
    PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
    -- AppleScript / Terminal need TMPDIR for mktemp
    TMPDIR = os.getenv("TMPDIR") or "/tmp",
    -- locale so whisper-cli output isn't garbled
    LANG = os.getenv("LANG") or "en_US.UTF-8",
    LC_ALL = os.getenv("LC_ALL") or "en_US.UTF-8",
  }
  for k, v in pairs(M.env) do
    if v ~= nil then env[k] = tostring(v) end
  end
  return env
end

local function newWavPath()
  -- per-invocation WAV file so concurrent / rapid presses can't race
  return string.format("/tmp/voice-prompt-%d.wav", os.time() * 1000 + math.random(0, 999))
end

local function startSox()
  if soxTask then return end
  soxWav = newWavPath()
  soxStartedAt = hs.timer.absoluteTime()

  local task = hs.task.new(SOX, function(exitCode, _, stderr)
    -- Sox returns non-zero when killed by SIGTERM/SIGINT; that's expected.
    if exitCode ~= 0 and exitCode ~= 130 and exitCode ~= 2 and exitCode ~= 143 and exitCode ~= 15 then
      print("[voice-prompt] sox exit " .. tostring(exitCode) .. ": " .. tostring(stderr))
    end
    soxTask = nil
  end, {
    "-d",                  -- default input device
    "-q",                  -- quiet (no progress spam in stderr)
    "-r", SAMPLE_RATE,
    "-c", CHANNELS,
    "-b", BIT_DEPTH,
    soxWav,
    -- NO silence trim. We want to capture every word, even the first half-second.
  })
  task:setEnvironment(envForPipeline())
  task:start()
  soxTask = task
end

local pipelineTimeout = nil

local function clearPipelineState()
  pipelineTask = nil
  if pipelineTimeout then
    pipelineTimeout:stop()
    pipelineTimeout = nil
  end
end

local function runPipelineForWav(wavPath)
  if pipelineTask then
    notify("voice-prompt", "pipeline still running, skipping")
    return
  end

  local fileSize = (function()
    local f = io.open(wavPath, "rb")
    if not f then return 0 end
    local s = f:seek("end") or 0
    f:close()
    return s
  end)()
  if fileSize <= 44 then
    notify("voice-prompt", "no audio captured (held too briefly?)")
    print(string.format("[voice-prompt] discarded empty WAV %s (%d bytes)", wavPath, fileSize))
    os.remove(wavPath)
    return
  end

  print(string.format("[voice-prompt] running pipeline on %s (%d bytes)", wavPath, fileSize))

  local env = envForPipeline()
  env.WAV_FILE = wavPath  -- pipeline.sh reads this

  local task = hs.task.new("/bin/bash", function(exitCode, stdout, stderr)
    clearPipelineState()
    -- Clean up the per-invocation WAV. pipeline.sh has already consumed it.
    os.remove(wavPath)
    if exitCode ~= 0 then
      print("[voice-prompt] pipeline exit " .. tostring(exitCode))
      print("stdout: " .. (stdout or ""))
      print("stderr: " .. (stderr or ""))
    end
  end, { PIPELINE })
  task:setEnvironment(env)

  local ok = pcall(function() task:start() end)
  if not ok then
    print("[voice-prompt] hs.task:start() failed; ignoring")
    notify("voice-prompt", "launch failed (see console)")
    os.remove(wavPath)
    return
  end

  pipelineTask = task
  -- Hard cap: if anything is still alive after 5 minutes, force-clear.
  pipelineTimeout = hs.timer.doAfter(300, function()
    print("[voice-prompt] pipeline timeout reached; clearing state")
    if pipelineTask then pcall(function() pipelineTask:terminate() end) end
    clearPipelineState()
  end)
end

local function stopSoxAndRunPipeline()
  -- Capture the WAV path *now* before we let any new sox claim it.
  local wavToProcess = soxWav
  local heldMs = 0
  if soxStartedAt then
    heldMs = (hs.timer.absoluteTime() - soxStartedAt) / 1e6
  end
  soxWav = nil
  soxStartedAt = nil

  -- Reject ultra-short taps; sox warmup eats ~200ms so anything less = no audio.
  if heldMs < MIN_HOLD_MS then
    print(string.format("[voice-prompt] hold too short (%.0fms); ignoring", heldMs))
    if soxTask then pcall(function() soxTask:terminate() end) end
    if wavToProcess then os.remove(wavToProcess) end
    return
  end

  -- Tell sox to wrap up. Then poll until it has actually exited (not just timed timer).
  if soxTask then
    pcall(function() soxTask:terminate() end)
  end

  local pollAttempts = 0
  local function whenReady()
    pollAttempts = pollAttempts + 1
    if soxTask == nil then
      -- sox callback fired => process is gone, file is closed, safe to read.
      runPipelineForWav(wavToProcess)
    elseif pollAttempts > 30 then
      -- 30 * 50ms = 1.5s; force-kill and proceed anyway.
      print("[voice-prompt] sox didn't exit; force-killing")
      pcall(function()
        os.execute("pkill -KILL -f 'sox.*voice-prompt-' 2>/dev/null")
      end)
      soxTask = nil
      runPipelineForWav(wavToProcess)
    else
      hs.timer.doAfter(0.05, whenReady)
    end
  end
  hs.timer.doAfter(0.05, whenReady)
end

-- ----------------------------------------------------------------
-- HOLD mode (right-Option held = recording)
-- ----------------------------------------------------------------
-- Watches flagsChanged. When right-Option transitions down -> start sox;
-- when it transitions up -> stop and run pipeline.
function M.startHoldMode()
  local masks = hs.eventtap.event.rawFlagMasks
  local RIGHT_ALT = masks.deviceRightAlternate  -- NX_DEVICERALTKEYMASK
  local rightAltDown = false

  local tap = hs.eventtap.new({ hs.eventtap.event.types.flagsChanged }, function(e)
    local raw     = e:rawFlags()
    local pressed = (raw & RIGHT_ALT) ~= 0

    if pressed and not rightAltDown then
      rightAltDown = true
      if not recording then
        recording = true
        showRecordingHud()
        startSox()
      end
    elseif not pressed and rightAltDown then
      rightAltDown = false
      if recording then
        recording = false
        hideRecordingHud()
        stopSoxAndRunPipeline()
      end
    end
    return false  -- don't swallow; modifier still behaves normally for other apps
  end)
  tap:start()
  M._holdTap = tap
  print(string.format("[voice-prompt] hold mode active (hold right-Option, mask=0x%08x)", RIGHT_ALT))
end

-- ----------------------------------------------------------------
-- TOGGLE mode (cmd+shift+space to start/stop)
-- ----------------------------------------------------------------
function M.startToggleMode()
  hs.hotkey.bind({ "cmd", "shift" }, "space", function()
    if recording then
      recording = false
      hideRecordingHud()
      stopSoxAndRunPipeline()
    else
      recording = true
      showRecordingHud()
      startSox()
    end
  end)
  print("[voice-prompt] toggle mode active (cmd+shift+space)")
end

-- ----------------------------------------------------------------
-- env loader (keeps secrets out of this file)
-- ----------------------------------------------------------------
function M.setEnv(t)
  for k, v in pairs(t) do M.env[k] = v end
end

return M
