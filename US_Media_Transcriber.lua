require "import"
import "com.androlua.LuaDialog"
import "com.androlua.Http"
import "android.widget.*"
import "android.view.*"
import "android.view.accessibility.AccessibilityEvent"
import "android.view.accessibility.AccessibilityNodeInfo"
import "android.content.Context"
import "android.content.Intent"
import "android.content.ClipboardManager"
import "android.content.ClipData"
import "android.net.Uri"
import "android.provider.MediaStore"
import "android.media.*"
import "android.os.*"
import "android.graphics.Typeface"
import "android.graphics.drawable.ColorDrawable"
import "java.io.*"
import "java.net.*"
import "java.lang.*"
import "java.nio.ByteBuffer"
import "java.util.ArrayList"
import "java.text.SimpleDateFormat"
import "java.util.Date"
import "java.util.Locale"
local cjson = require "cjson"

local context = activity or service
local mainHandler = Handler(Looper.getMainLooper())
local prefs = context.getSharedPreferences("US_Media_Transcriber_Prefs", Context.MODE_PRIVATE)
local oldPrefs = context.getSharedPreferences("US_Audio_Transcriber_Prefs", Context.MODE_PRIVATE)
local cacheDir = (context.getExternalCacheDir() or context.getCacheDir()).getAbsolutePath()

-- ================= CONSTANTS =================
local APP_NAME = "US Media Transcriber"
local APP_VERSION = "2.4"
local CREATOR_NAME = "Mohammad Usman"
local WHATSAPP_LOCAL = "03261421100"
local WHATSAPP_INTL = "923261421100"

local APP_DESCRIPTION = [[US Media Transcriber

US Media Transcriber converts your audio and video files into clean, accurate text scripts in seconds. It is lightweight, easy to use, and designed for smooth screen reader navigation.

Key Features:
- Audio & Video Support: Extract text scripts from voice notes, recordings, lectures, and videos directly from your phone storage.
- Smart Media Browser: Browse audio and video files sorted newest first, listen to a quick preview, and select your file easily.
- Multi-Language Support: Automatically detects the spoken language or lets you choose from popular languages including English, Urdu, Roman Urdu, Arabic, Hindi, and more.
- Live Count & One-Tap Copy: View or edit your script right on the main screen with a live character count and a dedicated Copy button.
- Support & Error Report: Includes an Error Report and direct support contact inside Settings whenever you need assistance.

How to Use:
1. Open Settings and save your API key.
2. Tap Browse, select Select Audio or Select Video, choose your file, and tap Done.
3. Tap Generate Script and wait for 100% completion. Your script will appear in the box ready to read or copy.]]

local MODES = {
    { code = "auto",   name = "Auto" },
    { code = "groq",   name = "Groq" },
    { code = "gemini", name = "Gemini" },
}

local LANGUAGES = {
    { code = "auto",  name = "Auto Detect" },
    { code = "en_us", name = "English (US)" },
    { code = "en_gb", name = "English (UK)" },
    { code = "ur",    name = "Urdu" },
    { code = "roman", name = "Roman Urdu" },
    { code = "ar",    name = "Arabic" },
    { code = "hi",    name = "Hindi" },
    { code = "pa",    name = "Punjabi" },
    { code = "ps",    name = "Pashto" },
    { code = "sd",    name = "Sindhi" },
    { code = "bal",   name = "Balochi" },
    { code = "fa",    name = "Persian (Farsi)" },
    { code = "tr",    name = "Turkish" },
    { code = "bn",    name = "Bengali" },
    { code = "es",    name = "Spanish" },
    { code = "fr",    name = "French" },
    { code = "de",    name = "German" },
    { code = "it",    name = "Italian" },
    { code = "pt",    name = "Portuguese" },
    { code = "ru",    name = "Russian" },
    { code = "zh",    name = "Chinese (Mandarin)" },
    { code = "ja",    name = "Japanese" },
    { code = "ko",    name = "Korean" },
    { code = "id",    name = "Indonesian" },
    { code = "ms",    name = "Malay" },
    { code = "ta",    name = "Tamil" },
    { code = "te",    name = "Telugu" },
    { code = "mr",    name = "Marathi" },
    { code = "gu",    name = "Gujarati" },
    { code = "nl",    name = "Dutch" },
    { code = "pl",    name = "Polish" },
    { code = "uk",    name = "Ukrainian" },
    { code = "th",    name = "Thai" },
    { code = "vi",    name = "Vietnamese" },
    { code = "sw",    name = "Swahili" },
}

-- Session Epoch ensures any zombie thread from a previous open exits cleanly
local EPOCH_PATH    = cacheDir .. "/us_session_epoch.txt"
local SESSION_EPOCH = tostring(System.currentTimeMillis())
local DIAG_LOG_PATH = cacheDir .. "/us_transcriber_diag.log"

pcall(function()
    local f = io.open(EPOCH_PATH, "w")
    if f then f:write(SESSION_EPOCH); f:close() end
end)

-- ================= LOAD SAVED SETTINGS =================
local function getSavedPref(key, defaultVal)
    local v = prefs.getString(key, "")
    if v == "" and oldPrefs then
        local oldV = oldPrefs.getString(key, "")
        if oldV ~= "" then
            prefs.edit().putString(key, oldV).apply()
            return oldV
        end
    end
    if v == "" then return defaultVal end
    return v
end

local groqApiKey   = getSavedPref("groq_api_key", "")
local geminiApiKey = getSavedPref("gemini_api_key", "")
local selectedMode = getSavedPref("mode", getSavedPref("engine", "auto"))
local selectedLang = getSavedPref("language", "auto")

-- ================= RUNTIME STATE =================
local selectedMedia = nil
local isRunning = false
local pollSessionId = 0
local activeRunId = nil
local activeStopPath = nil
local activeProgPath = nil
local activeResPath = nil
local previewPlayer = nil
local mainDialog = nil
local mainViews = {}

-- Forward declarations for step-by-step navigation
local showBrowseDialog
local showMediaManagerDialog
local showSettingsDialog

-- ================= SAFE CACHE & JUNK CLEANER =================
local function cleanupTempCache(includeModelAndDiag, onlyOlderThanMs)
    local nowMs = System.currentTimeMillis()
    pcall(function()
        local dir = File(cacheDir)
        local files = dir.listFiles()
        if files ~= nil then
            for i = 0, #files - 1 do
                local f = files[i]
                if f ~= nil then
                    local name = tostring(f.getName() or "")
                    local isTemp = name:find("^us_vid_audio_")
                        or name:find("^us_chunk_")
                        or name:find("^us_stop_")
                        or name:find("^us_prog_")
                        or name:find("^us_res_")
                        or name == "us_stop.flag"
                        or name == "us_prog.txt"
                        or name == "us_res.json"
                    local isExtra = includeModelAndDiag and (
                        name:find("^us_models_")
                        or name == "us_transcriber_diag.log"
                    )
                    if isTemp or isExtra then
                        local okAge = true
                        if onlyOlderThanMs and onlyOlderThanMs > 0 then
                            local age = nowMs - f.lastModified()
                            if age < onlyOlderThanMs then okAge = false end
                        end
                        if okAge then
                            pcall(function() f.delete() end)
                        end
                    end
                end
            end
        end
    end)
end

local function cleanupRunIpc(stopP, progP, resP)
    if stopP then pcall(function() File(stopP).delete() end) end
    if progP then
        pcall(function() File(progP).delete() end)
        pcall(function() File(progP .. ".tmp").delete() end)
    end
    if resP then
        pcall(function() File(resP).delete() end)
        pcall(function() File(resP .. ".tmp").delete() end)
    end
end

-- Safely remove stale temp files older than 3 minutes on startup (never disrupts closing zombie threads)
cleanupTempCache(false, 180000)

-- ================= DIAGNOSTIC / ERROR REPORT SYSTEM =================
local diagEvents = {}
local diagState = {
    groqKeyTest = "Not tested",
    geminiKeyTest = "Not tested",
    lastAudioScan = "Not scanned",
    lastVideoScan = "Not scanned",
    lastPreview = "None",
    lastVideoExtract = "Not used",
    lastModelDiscovery = "None",
    lastEngineUsed = "None",
    lastHttpStatus = "None",
    lastCopyStatus = "None",
    lastWorkerMode = "None",
    lastCacheCleanup = "Safe cleanup on startup",
    lastError = "No errors recorded",
}

local function nowTimeStr()
    local ok, s = pcall(function()
        return SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(Date())
    end)
    return ok and s or tostring(System.currentTimeMillis())
end

local function logDiag(category, message)
    local entry = "[" .. nowTimeStr() .. "] [" .. tostring(category) .. "] " .. tostring(message)
    table.insert(diagEvents, entry)
    if #diagEvents > 60 then table.remove(diagEvents, 1) end
    pcall(function()
        local f = io.open(DIAG_LOG_PATH, "a")
        if f then f:write(entry .. "\n"); f:close() end
    end)
end

local function recordError(where, errMsg)
    local clean = tostring(errMsg or "Unknown error")
    diagState.lastError = "[" .. tostring(where) .. "] " .. clean
    logDiag("ERROR:" .. tostring(where), clean)
end

local function buildDiagnosticReport()
    local freeMb = "Unknown"
    pcall(function()
        freeMb = string.format("%.1f MB", File(cacheDir).getUsableSpace() / (1024 * 1024))
    end)
    local deviceInfo = "Unknown"
    pcall(function()
        deviceInfo = tostring(Build.MANUFACTURER) .. " " .. tostring(Build.MODEL)
            .. " | Android " .. tostring(Build.VERSION.RELEASE)
            .. " (SDK " .. tostring(Build.VERSION.SDK_INT) .. ")"
    end)

    local mediaInfo = "None"
    if selectedMedia then
        local szMb = string.format("%.2f MB", (selectedMedia.size or 0) / (1024 * 1024))
        mediaInfo = tostring(selectedMedia.mediaType) .. " | " .. tostring(selectedMedia.name)
            .. " | " .. tostring(selectedMedia.durationText) .. " | " .. szMb
    end

    local lines = {
        "=== " .. APP_NAME .. " v" .. APP_VERSION .. " Diagnostic Report ===",
        "Time: " .. nowTimeStr(),
        "Device: " .. deviceInfo,
        "Cache Free Space: " .. freeMb,
        "",
        "--- Settings & API Status ---",
        "Mode: " .. tostring(selectedMode),
        "Language: " .. tostring(selectedLang),
        "Groq API Key: " .. ((groqApiKey ~= "") and "Saved" or "Not Set") .. " | Test: " .. diagState.groqKeyTest,
        "Gemini API Key: " .. ((geminiApiKey ~= "") and "Saved" or "Not Set") .. " | Test: " .. diagState.geminiKeyTest,
        "",
        "--- Feature Diagnostics ---",
        "Worker Mode: " .. diagState.lastWorkerMode,
        "Cache Cleanup: " .. diagState.lastCacheCleanup,
        "Audio Manager Scan: " .. diagState.lastAudioScan,
        "Video Manager Scan: " .. diagState.lastVideoScan,
        "Selected Media: " .. mediaInfo,
        "Preview Player: " .. diagState.lastPreview,
        "Video Audio Extractor: " .. diagState.lastVideoExtract,
        "Model Discovery: " .. diagState.lastModelDiscovery,
        "Last Engine Used: " .. diagState.lastEngineUsed,
        "Last HTTP Status: " .. diagState.lastHttpStatus,
        "Clipboard / Copy: " .. diagState.lastCopyStatus,
        "Last Error: " .. diagState.lastError,
        "",
        "--- Recent Event Log ---",
    }

    if #diagEvents == 0 then
        table.insert(lines, "(No events logged yet)")
    else
        for _, ev in ipairs(diagEvents) do table.insert(lines, ev) end
    end
    return table.concat(lines, "\n")
end

logDiag("INIT", APP_NAME .. " v" .. APP_VERSION .. " started (epoch " .. SESSION_EPOCH .. ")")

-- ================= UI & ACCESSIBILITY HELPERS =================
local function runOnUi(fn)
    mainHandler.post(Runnable({ run = function() pcall(fn) end }))
end

local function showToast(msg)
    runOnUi(function()
        Toast.makeText(context, tostring(msg), Toast.LENGTH_SHORT).show()
    end)
end

local function announceSR(msg)
    if not msg or msg == "" then return end
    runOnUi(function()
        if mainViews.statusText then
            pcall(function() mainViews.statusText.announceForAccessibility(tostring(msg)) end)
        end
    end)
end

local function moveFocusToStatus(speakFallback)
    runOnUi(function()
        local v = mainViews.statusText
        if not v then return end
        pcall(function() v.setFocusable(true) end)
        pcall(function() v.setFocusableInTouchMode(true) end)
        pcall(function() v.requestFocus() end)
        local moved = false
        pcall(function()
            moved = v.performAccessibilityAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS, nil)
        end)
        pcall(function()
            v.sendAccessibilityEvent(AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED)
        end)
        if (not moved) and speakFallback and speakFallback ~= "" then
            pcall(function() v.announceForAccessibility(tostring(speakFallback)) end)
        end
    end)
end

local function updateStatus(msg, speakText)
    runOnUi(function()
        if mainViews.statusText then
            mainViews.statusText.setText(tostring(msg))
            if speakText and speakText ~= "" then
                pcall(function() mainViews.statusText.announceForAccessibility(tostring(speakText)) end)
            end
        end
    end)
end

-- Permanently locks full-screen height & pins bottom bar right above phone Home/Back bar
local function openFullScreenDialog(rootView, cancelable, onHardwareBack)
    local dlg = LuaDialog(context)
    pcall(function() dlg.getWindow().requestFeature(Window.FEATURE_NO_TITLE) end)
    dlg.setCancelable(cancelable == true)
    dlg.setView(View(context))
    dlg.show()

    pcall(function()
        local win = dlg.getWindow()
        if win then
            win.setBackgroundDrawable(ColorDrawable(0xFFFAFAFA))
            win.getDecorView().setPadding(0, 0, 0, 0)
            pcall(function()
                if Build.VERSION.SDK_INT >= 30 then
                    win.setDecorFitsSystemWindows(true)
                end
            end)
            win.clearFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
            win.clearFlags(WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)
            win.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            win.setSoftInputMode(
                WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN
                + WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
            )

            local lp = win.getAttributes()
            lp.width = WindowManager.LayoutParams.MATCH_PARENT
            lp.height = WindowManager.LayoutParams.MATCH_PARENT
            lp.gravity = Gravity.FILL
            lp.x = 0
            lp.y = 0
            win.setAttributes(lp)
            win.setLayout(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT)
        end
    end)

    pcall(function() rootView.setFitsSystemWindows(true) end)

    local okSet = pcall(function()
        dlg.setContentView(rootView, ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))
    end)
    if not okSet then
        pcall(function() dlg.setContentView(rootView) end)
    end

    pcall(function()
        local rlp = rootView.getLayoutParams()
        if rlp then
            rlp.width = ViewGroup.LayoutParams.MATCH_PARENT
            rlp.height = ViewGroup.LayoutParams.MATCH_PARENT
            rootView.setLayoutParams(rlp)
        end
    end)

    pcall(function()
        if Build.VERSION.SDK_INT >= 30 then
            local insetTypes = WindowInsets.Type.systemBars() + WindowInsets.Type.ime()
            rootView.setOnApplyWindowInsetsListener(luajava.createProxy("android.view.View$OnApplyWindowInsetsListener", {
                onApplyWindowInsets = function(v, insets)
                    local sb = insets.getInsets(insetTypes)
                    v.setPadding(sb.left, sb.top, sb.right, sb.bottom)
                    return insets
                end
            }))
            rootView.requestApplyInsets()
        end
    end)

    if onHardwareBack then
        pcall(function()
            dlg.setOnCancelListener(luajava.createProxy("android.content.DialogInterface$OnCancelListener", {
                onCancel = function()
                    pcall(onHardwareBack)
                end
            }))
        end)
    end

    return dlg
end

local function copyToClipboard(label, text)
    local ok, err = pcall(function()
        local cb = context.getSystemService(Context.CLIPBOARD_SERVICE)
        cb.setPrimaryClip(ClipData.newPlainText(label, tostring(text)))
    end)
    if ok then
        diagState.lastCopyStatus = "OK (" .. label .. ")"
        return true
    else
        diagState.lastCopyStatus = "Failed: " .. tostring(err)
        recordError("Clipboard", err)
        return false
    end
end

local function openWhatsApp(prefillText)
    local ok, err = pcall(function()
        local url = "https://wa.me/" .. WHATSAPP_INTL
        if prefillText and prefillText ~= "" then
            url = url .. "?text=" .. URLEncoder.encode(prefillText, "UTF-8")
        end
        local intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    end)
    if not ok then
        recordError("WhatsApp", err)
        showToast("Could not open WhatsApp. Please copy the number and contact manually.")
    end
end

local function countChars(str)
    if not str or str == "" then return 0 end
    local ok, n = pcall(utf8.len, str)
    if ok and n then return n end
    local ok2, jn = pcall(function() return String(str).length() end)
    if ok2 and jn then return jn end
    return #str
end

local function formatDurationText(ms)
    local totalSec = math.floor((tonumber(ms) or 0) / 1000)
    local h = math.floor(totalSec / 3600)
    local m = math.floor((totalSec % 3600) / 60)
    local s = totalSec % 60
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%d:%02d min", m, s)
end

local function labelOf(list, code)
    for _, it in ipairs(list) do
        if it.code == code then return it.name end
    end
    return list[1].name
end

local function stopPreview()
    pcall(function()
        if previewPlayer ~= nil then
            if previewPlayer.isPlaying() then previewPlayer.stop() end
            previewPlayer.reset()
            previewPlayer.release()
            previewPlayer = nil
        end
    end)
end

local function writeStopFlag(stopPath)
    if not stopPath then return end
    pcall(function()
        local f = io.open(stopPath, "w")
        if f then f:write("1"); f:close() end
    end)
end

local function readTextFile(path)
    if not path then return nil end
    local f = io.open(path, "r")
    if not f then return nil end
    local txt = f:read("*a")
    f:close()
    return txt
end

-- ================= MEDIASTORE LOADER (AUDIO & VIDEO) =================
local function loadDeviceMedia(mediaType)
    local list = {}
    local isVideo = (mediaType == "video")
    local ok, err = pcall(function()
        local uri = isVideo and MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            or MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        local colName = MediaStore.MediaColumns.DISPLAY_NAME
        local colData = MediaStore.MediaColumns.DATA
        local colMod = MediaStore.MediaColumns.DATE_MODIFIED
        local colDur = isVideo and MediaStore.Video.VideoColumns.DURATION
            or MediaStore.Audio.AudioColumns.DURATION

        local projection = { colName, colData, colDur, colMod }
        local sortOrder = colMod .. " DESC"
        local cursor = context.getContentResolver().query(uri, projection, nil, nil, sortOrder)
        if cursor ~= nil then
            local nameIdx = cursor.getColumnIndex(colName)
            local dataIdx = cursor.getColumnIndex(colData)
            local durIdx = cursor.getColumnIndex(colDur)
            while cursor.moveToNext() do
                local path = (dataIdx >= 0) and cursor.getString(dataIdx) or nil
                local name = (nameIdx >= 0) and cursor.getString(nameIdx) or nil
                local dur = (durIdx >= 0) and cursor.getLong(durIdx) or 0
                if path and path ~= "" then
                    local f = File(path)
                    if f.exists() and f.length() > 0 then
                        table.insert(list, {
                            name = name or f.getName(),
                            path = path,
                            durationMs = dur,
                            durationText = formatDurationText(dur),
                            size = f.length(),
                            mediaType = mediaType
                        })
                    end
                end
            end
            cursor.close()
        end
    end)

    if ok then
        local summary = "OK (" .. tostring(#list) .. " files found)"
        if isVideo then diagState.lastVideoScan = summary else diagState.lastAudioScan = summary end
        logDiag("SCAN", mediaType .. ": " .. summary)
    else
        local failMsg = "Failed: " .. tostring(err)
        if isVideo then diagState.lastVideoScan = failMsg else diagState.lastAudioScan = failMsg end
        recordError("Scan:" .. mediaType, err)
    end
    return list
end

-- ================= ISOLATED BACKGROUND WORKER (UNIQUE SESSION, ZERO UPVALUES) =================
local function isolatedWorkerMain(
    a_run_id, a_epoch_path, a_epoch_val, a_path, a_is_video_int, a_dur_text,
    a_lang, a_lang_name, a_mode, a_groq_key, a_gemini_key, a_cache_dir,
    a_stop_path, a_prog_path, a_res_path
)
    require "import"
    import "android.media.*"
    import "java.io.*"
    import "java.net.*"
    import "java.lang.*"
    import "java.nio.ByteBuffer"
    local cjson = require "cjson"

    pcall(function() Thread.currentThread().setPriority(Thread.MIN_PRIORITY + 1) end)

    local diag = {
        videoExtract = "Not used",
        modelDiscovery = "None",
        engineUsed = "None",
        httpStatus = "None",
    }

    local lastPct = 0

    local function readFileStr(p)
        local f = io.open(p, "r")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end

    local function writeAtomic(dstPath, content)
        pcall(function()
            local tmp = dstPath .. ".tmp"
            local f = io.open(tmp, "w")
            if f then
                f:write(tostring(content))
                f:close()
                File(tmp).renameTo(File(dstPath))
            end
        end)
    end

    local function isSessionStale()
        if File(a_stop_path).exists() then return true end
        local curEpoch = readFileStr(a_epoch_path)
        if curEpoch and curEpoch ~= "" and curEpoch ~= a_epoch_val then
            return true
        end
        return false
    end

    local function checkStop()
        if isSessionStale() then
            error("CANCELLED_BY_USER")
        end
    end

    local function setProgress(pct)
        if isSessionStale() then return end
        local snapped = math.floor(pct / 5) * 5
        if snapped < 5 then snapped = 5 end
        if snapped > 95 then snapped = 95 end
        if snapped <= lastPct then return end
        lastPct = snapped
        writeAtomic(a_prog_path, tostring(lastPct) .. "|Processing: " .. tostring(lastPct) .. "% (" .. a_dur_text .. ")")
    end

    local function getExt(p)
        return string.lower(string.match(p or "", "%.([%w]+)$") or "mp3")
    end

    local function getMime(p, isVid)
        local lower = string.lower(p or "")
        if isVid then
            if lower:match("%.mp4$") then return "video/mp4"
            elseif lower:match("%.mkv$") then return "video/x-matroska"
            elseif lower:match("%.mov$") then return "video/quicktime"
            elseif lower:match("%.webm$") then return "video/webm"
            elseif lower:match("%.3gp$") then return "video/3gpp"
            elseif lower:match("%.avi$") then return "video/x-msvideo"
            else return "video/mp4" end
        end
        if lower:match("%.mp3$") then return "audio/mpeg"
        elseif lower:match("%.m4a$") then return "audio/mp4"
        elseif lower:match("%.mp4$") then return "audio/mp4"
        elseif lower:match("%.aac$") then return "audio/aac"
        elseif lower:match("%.wav$") then return "audio/wav"
        elseif lower:match("%.ogg$") then return "audio/ogg"
        elseif lower:match("%.opus$") then return "audio/opus"
        elseif lower:match("%.flac$") then return "audio/flac"
        elseif lower:match("%.webm$") then return "audio/webm"
        elseif lower:match("%.amr$") then return "audio/amr"
        elseif lower:match("%.3gp$") then return "audio/3gpp"
        else return "audio/mpeg" end
    end

    local function readAllUtf8(inStream)
        if inStream == nil then return "" end
        local reader = BufferedReader(InputStreamReader(inStream, "UTF-8"))
        local parts = {}
        local line = reader.readLine()
        while line ~= nil do
            parts[#parts + 1] = line
            line = reader.readLine()
        end
        pcall(function() reader.close() end)
        return table.concat(parts, "\n")
    end

    local function httpReq(method, urlStr, headers, bodyStr, readTimeout)
        checkStop()
        local conn = URL(urlStr).openConnection()
        conn.setConnectTimeout(45000)
        conn.setReadTimeout(readTimeout or 180000)
        conn.setRequestMethod(method)
        if headers then
            for k, v in pairs(headers) do conn.setRequestProperty(k, tostring(v)) end
        end
        if bodyStr ~= nil then
            conn.setDoOutput(true)
            local os_ = conn.getOutputStream()
            os_.write(String(bodyStr).getBytes("UTF-8"))
            os_.flush()
            os_.close()
        end
        local code = conn.getResponseCode()
        diag.httpStatus = method .. " -> HTTP " .. tostring(code)
        local ins = (code >= 200 and code < 300) and conn.getInputStream() or conn.getErrorStream()
        local txt = readAllUtf8(ins)
        pcall(function() conn.disconnect() end)
        return code, txt
    end

    -- Model list local cache (6-hour TTL per API key suffix so requests start instantly)
    local function keyTag(k)
        if not k or #k < 6 then return tostring(k or "") end
        return string.sub(k, -6)
    end

    local function loadModelCache(provider, apiKey)
        local p = a_cache_dir .. "/us_models_" .. provider .. ".json"
        local raw = readFileStr(p)
        if not raw or raw == "" then return nil end
        local ok, obj = pcall(cjson.decode, raw)
        if ok and type(obj) == "table"
            and obj.tag == keyTag(apiKey)
            and obj.ts and (System.currentTimeMillis() - tonumber(obj.ts)) < (6 * 3600 * 1000) then
            return obj
        end
        return nil
    end

    local function saveModelCache(provider, apiKey, payload)
        payload.tag = keyTag(apiKey)
        payload.ts = System.currentTimeMillis()
        writeAtomic(a_cache_dir .. "/us_models_" .. provider .. ".json", cjson.encode(payload))
    end

    -- Built-in video audio extractor (unique run ID file, no FFmpeg)
    local function extractAudioFromVideo(videoPath)
        checkStop()
        local outPath = a_cache_dir .. "/us_vid_audio_" .. a_run_id .. ".m4a"
        pcall(function() File(outPath).delete() end)

        local extractor = MediaExtractor()
        local muxer = nil
        local ok, err = pcall(function()
            extractor.setDataSource(videoPath)
            local audioTrack = -1
            local trackFormat = nil
            for i = 0, extractor.getTrackCount() - 1 do
                local fmt = extractor.getTrackFormat(i)
                local mime = fmt.getString(MediaFormat.KEY_MIME)
                if mime and string.sub(mime, 1, 6) == "audio/" then
                    audioTrack = i
                    trackFormat = fmt
                    break
                end
            end
            if audioTrack == -1 then
                error("No audio track found in the selected video file.")
            end
            extractor.selectTrack(audioTrack)

            muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            local dstTrack = muxer.addTrack(trackFormat)
            muxer.start()

            local BufferInfo = luajava.bindClass("android.media.MediaCodec$BufferInfo")
            local maxBuf = 256 * 1024
            pcall(function()
                local m = trackFormat.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
                if m and m > maxBuf then maxBuf = m end
            end)
            local byteBuf = ByteBuffer.allocate(maxBuf)
            local info = BufferInfo()
            local step = 0

            while true do
                step = step + 1
                if step % 120 == 0 then
                    checkStop()
                    Thread.yield()
                end
                byteBuf.clear()
                local sampleSize = extractor.readSampleData(byteBuf, 0)
                if sampleSize < 0 then break end
                local pts = extractor.getSampleTime()
                if pts < 0 then pts = 0 end
                info.offset = 0
                info.size = sampleSize
                info.flags = extractor.getSampleFlags()
                info.presentationTimeUs = pts
                muxer.writeSampleData(dstTrack, byteBuf, info)
                extractor.advance()
            end
            muxer.stop()
        end)

        pcall(function() if muxer then muxer.release() end end)
        pcall(function() extractor.release() end)

        if ok and File(outPath).exists() and File(outPath).length() > 0 then
            diag.videoExtract = "OK (" .. string.format("%.2f MB", File(outPath).length() / (1024 * 1024)) .. ")"
            return outPath, true
        else
            pcall(function() File(outPath).delete() end)
            diag.videoExtract = "Failed: " .. tostring(err)
            return nil, false
        end
    end

    -- Silent large audio splitters for Groq (>24 MB, unique run ID)
    local function splitM4a(srcPath, chunkDurSec)
        local chunks = {}
        local extractor = MediaExtractor()
        extractor.setDataSource(srcPath)
        local audioTrack = -1
        local trackFormat = nil
        for i = 0, extractor.getTrackCount() - 1 do
            local fmt = extractor.getTrackFormat(i)
            local mime = fmt.getString(MediaFormat.KEY_MIME)
            if mime and string.sub(mime, 1, 6) == "audio/" then
                audioTrack = i
                trackFormat = fmt
                break
            end
        end
        if audioTrack == -1 then extractor.release(); error("No audio track found") end
        extractor.selectTrack(audioTrack)

        local BufferInfo = luajava.bindClass("android.media.MediaCodec$BufferInfo")
        local maxBuf = 256 * 1024
        pcall(function()
            local m = trackFormat.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
            if m and m > maxBuf then maxBuf = m end
        end)
        local byteBuf = ByteBuffer.allocate(maxBuf)
        local info = BufferInfo()
        local chunkLimitUs = chunkDurSec * 1000000
        local partIdx = 1

        local function newMuxer(idx)
            local p = a_cache_dir .. "/us_chunk_" .. a_run_id .. "_" .. tostring(idx) .. ".m4a"
            pcall(function() File(p).delete() end)
            local mux = MediaMuxer(p, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            local dt = mux.addTrack(trackFormat)
            mux.start()
            return mux, dt, p
        end

        local muxer, dstTrack, curPath = newMuxer(partIdx)
        local chunkStartUs = -1
        local hasSamples = false
        local step = 0

        while true do
            step = step + 1
            if step % 120 == 0 then checkStop(); Thread.yield() end
            byteBuf.clear()
            local sampleSize = extractor.readSampleData(byteBuf, 0)
            if sampleSize < 0 then break end
            local pts = extractor.getSampleTime()
            if chunkStartUs < 0 then chunkStartUs = pts end

            if (pts - chunkStartUs) >= chunkLimitUs and hasSamples then
                muxer.stop(); muxer.release()
                table.insert(chunks, curPath)
                partIdx = partIdx + 1
                muxer, dstTrack, curPath = newMuxer(partIdx)
                chunkStartUs = pts
                hasSamples = false
            end

            local relPts = pts - chunkStartUs
            if relPts < 0 then relPts = 0 end
            info.offset = 0
            info.size = sampleSize
            info.flags = extractor.getSampleFlags()
            info.presentationTimeUs = relPts
            muxer.writeSampleData(dstTrack, byteBuf, info)
            hasSamples = true
            extractor.advance()
        end

        pcall(function()
            if hasSamples then muxer.stop(); table.insert(chunks, curPath) end
            muxer.release()
        end)
        pcall(function() extractor.release() end)
        return chunks
    end

    local function splitMp3(srcPath, targetBytes)
        local chunks = {}
        local fis = FileInputStream(File(srcPath))
        local buf = byte[32768]
        local partIdx = 1
        local curOut, curPath, curBytes = nil, nil, 0

        local function openNext()
            if curOut then curOut.flush(); curOut.close() end
            curPath = a_cache_dir .. "/us_chunk_" .. a_run_id .. "_" .. tostring(partIdx) .. ".mp3"
            pcall(function() File(curPath).delete() end)
            curOut = FileOutputStream(curPath)
            table.insert(chunks, curPath)
            partIdx = partIdx + 1
            curBytes = 0
        end

        openNext()
        local n = fis.read(buf)
        while n ~= -1 do
            checkStop()
            if curBytes >= targetBytes then
                local splitAt = -1
                for i = 0, n - 2 do
                    local b1, b2 = buf[i], buf[i + 1]
                    if b1 < 0 then b1 = b1 + 256 end
                    if b2 < 0 then b2 = b2 + 256 end
                    if b1 == 255 and b2 >= 224 then splitAt = i; break end
                end
                if splitAt > 0 then
                    curOut.write(buf, 0, splitAt)
                    openNext()
                    curOut.write(buf, splitAt, n - splitAt)
                    curBytes = n - splitAt
                else
                    openNext()
                    curOut.write(buf, 0, n)
                    curBytes = n
                end
            else
                curOut.write(buf, 0, n)
                curBytes = curBytes + n
            end
            n = fis.read(buf)
        end
        pcall(function() if curOut then curOut.flush(); curOut.close() end end)
        pcall(function() fis.close() end)
        return chunks
    end

    local function writeLeInt(out, val)
        out.write(val % 256)
        out.write(math.floor(val / 256) % 256)
        out.write(math.floor(val / 65536) % 256)
        out.write(math.floor(val / 16777216) % 256)
    end

    local function splitWav(srcPath, targetBytes)
        local chunks = {}
        local fis = FileInputStream(File(srcPath))
        local header = byte[44]
        if fis.read(header, 0, 44) < 44 then fis.close(); error("Invalid WAV file") end
        targetBytes = targetBytes - (targetBytes % 4)
        local buf = byte[32768]
        local partIdx = 1

        while true do
            checkStop()
            local cp = a_cache_dir .. "/us_chunk_" .. a_run_id .. "_" .. tostring(partIdx) .. ".wav"
            pcall(function() File(cp).delete() end)
            local raf = RandomAccessFile(cp, "rw")
            raf.write(header, 0, 44)
            local written, eof = 0, false
            while written < targetBytes do
                local n = fis.read(buf, 0, math.min(32768, targetBytes - written))
                if n == -1 then eof = true; break end
                raf.write(buf, 0, n)
                written = written + n
            end
            if written > 0 then
                raf.seek(4); writeLeInt(raf, 36 + written)
                raf.seek(40); writeLeInt(raf, written)
                raf.close()
                table.insert(chunks, cp)
                partIdx = partIdx + 1
            else
                raf.close(); pcall(function() File(cp).delete() end)
            end
            if eof then break end
        end
        pcall(function() fis.close() end)
        return chunks
    end

    local function prepareGroqChunks(filePath)
        local f = File(filePath)
        if not f.exists() or f.length() <= 0 then
            error("Selected audio file could not be read.")
        end
        if f.length() <= 24 * 1024 * 1024 then return { filePath }, false end
        local ext = getExt(filePath)
        local ok, chunks
        if ext == "m4a" or ext == "mp4" or ext == "aac" then
            ok, chunks = pcall(splitM4a, filePath, 900)
        elseif ext == "mp3" then
            ok, chunks = pcall(splitMp3, filePath, 18 * 1024 * 1024)
        elseif ext == "wav" then
            ok, chunks = pcall(splitWav, filePath, 18 * 1024 * 1024)
        else
            ok, chunks = pcall(splitM4a, filePath, 900)
        end
        if ok and type(chunks) == "table" and #chunks > 0 then return chunks, true end
        return nil, false
    end

    -- Dynamic free model discovery with cache (Groq)
    local function discoverGroqModels(apiKey)
        local cached = loadModelCache("groq", apiKey)
        if cached and type(cached.whisper) == "table" and #cached.whisper > 0 then
            diag.modelDiscovery = "Groq (cached): " .. tostring(#cached.whisper) .. " audio"
            return cached.whisper, cached.chat or {}
        end

        local whisperModels, chatModels = {}, {}
        local ok, code, txt = pcall(httpReq, "GET", "https://api.groq.com/openai/v1/models", {
            ["Authorization"] = "Bearer " .. apiKey
        }, nil, 25000)

        if ok and code == 200 then
            local pok, parsed = pcall(cjson.decode, txt)
            if pok and parsed and type(parsed.data) == "table" then
                for _, m in ipairs(parsed.data) do
                    local id = tostring(m.id or "")
                    local low = string.lower(id)
                    if low:find("whisper", 1, true) then
                        table.insert(whisperModels, id)
                    elseif id ~= ""
                        and not low:find("guard", 1, true)
                        and not low:find("tts", 1, true)
                        and not low:find("playai", 1, true)
                        and not low:find("orpheus", 1, true)
                        and not low:find("compound", 1, true)
                        and not low:find("vision", 1, true)
                        and not low:find("safeguard", 1, true) then
                        table.insert(chatModels, id)
                    end
                end
            end
        end

        table.sort(whisperModels, function(a, b)
            local la, lb = string.lower(a), string.lower(b)
            local sa = (la:find("turbo", 1, true) and 3 or 0) + (la:find("v3", 1, true) and 2 or 0)
            local sb = (lb:find("turbo", 1, true) and 3 or 0) + (lb:find("v3", 1, true) and 2 or 0)
            if sa ~= sb then return sa > sb end
            return a > b
        end)

        local function addUnique(tbl, id)
            for _, v in ipairs(tbl) do if v == id then return end end
            table.insert(tbl, id)
        end
        addUnique(whisperModels, "whisper-large-v3-turbo")
        addUnique(whisperModels, "whisper-large-v3")

        table.sort(chatModels, function(a, b)
            local function sc(s)
                local l = string.lower(s)
                if l:find("llama%-3%.3%-70b") then return 100 end
                if l:find("gpt%-oss%-120b") then return 95 end
                if l:find("qwen") then return 90 end
                if l:find("llama%-3%.1%-8b") then return 85 end
                if l:find("gpt%-oss%-20b") then return 80 end
                if l:find("llama") then return 70 end
                return 50
            end
            return sc(a) > sc(b)
        end)
        addUnique(chatModels, "llama-3.3-70b-versatile")
        addUnique(chatModels, "openai/gpt-oss-120b")
        addUnique(chatModels, "llama-3.1-8b-instant")

        saveModelCache("groq", apiKey, { whisper = whisperModels, chat = chatModels })
        diag.modelDiscovery = "Groq: " .. tostring(#whisperModels) .. " audio, " .. tostring(#chatModels) .. " text"
        return whisperModels, chatModels
    end

    -- Dynamic free model discovery with speed-first flash-lite priority + cache (Gemini)
    local function discoverGeminiModels(apiKey)
        local cached = loadModelCache("gemini", apiKey)
        if cached and type(cached.models) == "table" and #cached.models > 0 then
            diag.modelDiscovery = "Gemini (cached): " .. tostring(#cached.models) .. " available"
            return cached.models
        end

        local cands, seen = {}, {}
        local function addM(id, sc)
            id = id:gsub("^models/", "")
            if id == "" or seen[id] then return end
            seen[id] = true
            table.insert(cands, { id = id, score = sc })
        end

        local ok, code, txt = pcall(httpReq, "GET",
            "https://generativelanguage.googleapis.com/v1beta/models?key=" .. apiKey .. "&pageSize=100",
            nil, nil, 25000)

        if ok and code == 200 then
            local pok, parsed = pcall(cjson.decode, txt)
            if pok and parsed and type(parsed.models) == "table" then
                for _, m in ipairs(parsed.models) do
                    local name = tostring(m.name or ""):gsub("^models/", "")
                    local low = string.lower(name)
                    local supportsGen = false
                    if type(m.supportedGenerationMethods) == "table" then
                        for _, meth in ipairs(m.supportedGenerationMethods) do
                            if meth == "generateContent" then supportsGen = true; break end
                        end
                    end

                    if supportsGen
                        and low:match("^gemini%-")
                        and not low:find("pro", 1, true)
                        and not low:find("omni", 1, true)
                        and not low:find("imagen", 1, true)
                        and not low:find("veo", 1, true)
                        and not low:find("embedding", 1, true)
                        and not low:find("tts", 1, true)
                        and not low:find("live", 1, true)
                        and not low:find("nano", 1, true)
                        and not low:find("argon", 1, true)
                        and not low:find("carbon", 1, true)
                        and not low:find("neon", 1, true)
                        and not low:find("robotics", 1, true)
                        and not low:find("computer", 1, true)
                        and not low:find("research", 1, true)
                        and not low:find("image", 1, true)
                        and not low:match("^gemini%-1%.")
                        and not low:match("^gemini%-2%.0") then

                        local ver = tonumber(low:match("^gemini%-(%d+%.?%d*)")) or 0
                        local sc = ver * 50
                        -- Speed boost: prioritize fastest free flash-lite models first
                        if low:find("flash%-lite") then sc = sc + 200
                        elseif low:find("flash") then sc = sc + 120
                        elseif low:find("hydrogen") then sc = sc + 100
                        end
                        if low:find("preview", 1, true) or low:find("exp", 1, true) then sc = sc - 20 end
                        addM(name, sc)
                    end
                end
            end
        end

        table.sort(cands, function(a, b) return a.score > b.score end)
        local ordered = {}
        for _, c in ipairs(cands) do table.insert(ordered, c.id) end
        local fbs = {
            "gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-3.6-flash",
            "gemini-3.1-flash-lite", "gemini-4-hydrogen", "gemini-2.5-flash-lite", "gemini-2.5-flash"
        }
        for _, fb in ipairs(fbs) do
            if not seen[fb] then seen[fb] = true; table.insert(ordered, fb) end
        end
        saveModelCache("gemini", apiKey, { models = ordered })
        diag.modelDiscovery = "Gemini: " .. tostring(#ordered) .. " available"
        return ordered
    end

    -- Groq Upload & Transcribe
    local function groqUploadOne(filePath, modelId, apiKey, pctStart, pctEnd)
        checkStop()
        local file = File(filePath)
        if not file.exists() or file.length() <= 0 then
            error("Audio file not found for upload.")
        end
        local fileLen = file.length()
        local ext = getExt(filePath)
        local mime = getMime(filePath, false)
        local boundary = "----USMediaBoundary" .. tostring(System.currentTimeMillis())

        local conn = URL("https://api.groq.com/openai/v1/audio/transcriptions").openConnection()
        conn.setConnectTimeout(60000)
        conn.setReadTimeout(300000)
        conn.setDoInput(true)
        conn.setDoOutput(true)
        conn.setUseCaches(false)
        conn.setRequestMethod("POST")
        conn.setChunkedStreamingMode(32768)
        conn.setRequestProperty("Authorization", "Bearer " .. apiKey)
        conn.setRequestProperty("Content-Type", "multipart/form-data; boundary=" .. boundary)

        local dos = DataOutputStream(conn.getOutputStream())
        local function wUtf(s) dos.write(String(s).getBytes("UTF-8")) end
        local function addF(k, v)
            wUtf("--" .. boundary .. "\r\n")
            wUtf("Content-Disposition: form-data; name=\"" .. k .. "\"\r\n\r\n")
            wUtf(v .. "\r\n")
        end

        addF("model", modelId)
        addF("response_format", "json")
        addF("temperature", "0")

        local wLang = a_lang
        if a_lang == "roman" then
            wLang = "ur"
        elseif a_lang == "en_us" or a_lang == "en_gb" then
            wLang = "en"
        end
        if wLang ~= "auto" and wLang ~= "bal" then
            addF("language", wLang)
        end

        wUtf("--" .. boundary .. "\r\n")
        wUtf("Content-Disposition: form-data; name=\"file\"; filename=\"audio." .. ext .. "\"\r\n")
        wUtf("Content-Type: " .. mime .. "\r\n\r\n")

        local fis = FileInputStream(file)
        local buf = byte[32768]
        local sent = 0
        local n = fis.read(buf)
        while n ~= -1 do
            checkStop()
            dos.write(buf, 0, n)
            sent = sent + n
            if fileLen > 0 then
                setProgress(pctStart + ((sent / fileLen) * (pctEnd - pctStart)))
            end
            n = fis.read(buf)
        end
        fis.close()
        wUtf("\r\n--" .. boundary .. "--\r\n")
        dos.flush(); dos.close()

        local code = conn.getResponseCode()
        diag.httpStatus = "Groq -> HTTP " .. tostring(code)
        local ins = (code >= 200 and code < 300) and conn.getInputStream() or conn.getErrorStream()
        local resp = readAllUtf8(ins)
        pcall(function() conn.disconnect() end)
        return code, resp
    end

    local function runGroq(workPath, apiKey)
        diag.engineUsed = "Groq"
        setProgress(15)
        local whisperModels, chatModels = discoverGroqModels(apiKey)
        local chunks, isTemp = prepareGroqChunks(workPath)
        if not chunks then
            error("File exceeds 25 MB and could not be split automatically. Switch Mode to Auto or Gemini for very large files.")
        end

        local allTexts = {}
        local okAll, errAll = pcall(function()
            local totalC = #chunks
            local span = 70 / totalC
            for i, cp in ipairs(chunks) do
                checkStop()
                local pStart = 15 + ((i - 1) * span)
                local pUpEnd = pStart + (span * 0.65)
                local pDone = pStart + span
                local chunkText, lastErr = nil, ""

                for _, modelId in ipairs(whisperModels) do
                    checkStop()
                    local code, resp = groqUploadOne(cp, modelId, apiKey, pStart, pUpEnd)
                    if code == 200 then
                        local pok, parsed = pcall(cjson.decode, resp)
                        if pok and parsed and parsed.text then
                            chunkText = tostring(parsed.text):gsub("^%s+", ""):gsub("%s+$", "")
                            diag.engineUsed = "Groq (" .. modelId .. ")"
                            break
                        else
                            lastErr = "Could not parse Groq response."
                        end
                    elseif code == 401 or code == 403 then
                        error("Invalid Groq API key (HTTP " .. tostring(code) .. "). Please check Settings.")
                    elseif code == 429 or code == 404 or code == 503 or code == 500 then
                        lastErr = "Groq service busy or limit reached (HTTP " .. tostring(code) .. ")."
                    else
                        lastErr = "Groq error (HTTP " .. tostring(code) .. "): " .. string.sub(resp, 1, 160)
                        break
                    end
                end

                if chunkText == nil then error(lastErr ~= "" and lastErr or "Groq transcription failed.") end
                if chunkText ~= "" then table.insert(allTexts, chunkText) end
                setProgress(pDone)
            end
        end)

        if isTemp then
            for _, p in ipairs(chunks) do pcall(function() File(p).delete() end) end
        end
        if not okAll then error(errAll) end

        local script = table.concat(allTexts, "\n")
        if a_lang == "roman" and script ~= "" then
            setProgress(90)
            local sysP = "You are a transliteration engine. Convert the given Urdu text into natural Roman Urdu (Urdu written in English letters). Keep every word and meaning intact. Do NOT translate into English. Output ONLY the Roman Urdu text."
            for _, cid in ipairs(chatModels) do
                checkStop()
                local body = cjson.encode({
                    model = cid, temperature = 0,
                    messages = { { role = "system", content = sysP }, { role = "user", content = script } }
                })
                local okC, codeC, txtC = pcall(httpReq, "POST", "https://api.groq.com/openai/v1/chat/completions", {
                    ["Authorization"] = "Bearer " .. apiKey,
                    ["Content-Type"] = "application/json; charset=utf-8"
                }, body, 120000)
                if okC and codeC == 200 then
                    local pok, p = pcall(cjson.decode, txtC)
                    if pok and p and p.choices and p.choices[1] and p.choices[1].message then
                        local out = tostring(p.choices[1].message.content or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if out ~= "" then script = out; break end
                    end
                end
            end
        end
        setProgress(95)
        return script, nil
    end

    -- Gemini Files API Direct Binary Upload & Transcribe (Fast flash-lite + deferred remote delete)
    local function runGemini(workPath, isVid, apiKey)
        diag.engineUsed = "Gemini"
        setProgress(15)
        local freeModels = discoverGeminiModels(apiKey)

        local file = File(workPath)
        if not file.exists() or file.length() <= 0 then
            error("Media file not found for Gemini upload.")
        end
        local fileLen = file.length()
        local mime = getMime(workPath, isVid)

        checkStop()
        local conn = URL("https://generativelanguage.googleapis.com/upload/v1beta/files?key=" .. apiKey).openConnection()
        conn.setConnectTimeout(45000); conn.setReadTimeout(60000)
        conn.setRequestMethod("POST"); conn.setDoOutput(true)
        conn.setRequestProperty("X-Goog-Upload-Protocol", "resumable")
        conn.setRequestProperty("X-Goog-Upload-Command", "start")
        conn.setRequestProperty("X-Goog-Upload-Header-Content-Length", tostring(fileLen))
        conn.setRequestProperty("X-Goog-Upload-Header-Content-Type", mime)
        conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
        local os1 = conn.getOutputStream()
        os1.write(String(cjson.encode({ file = { display_name = "us_media_" .. a_run_id } })).getBytes("UTF-8"))
        os1.flush(); os1.close()

        local initCode = conn.getResponseCode()
        diag.httpStatus = "Gemini Upload Init -> HTTP " .. tostring(initCode)
        local uploadUrl = conn.getHeaderField("x-goog-upload-url") or conn.getHeaderField("X-Goog-Upload-URL")
        if initCode < 200 or initCode >= 300 or not uploadUrl or uploadUrl == "" then
            local errTxt = readAllUtf8(conn.getErrorStream())
            pcall(function() conn.disconnect() end)
            if initCode == 400 or initCode == 403 then
                error("Invalid Gemini API key or upload permission denied (HTTP " .. tostring(initCode) .. ").")
            end
            error("Gemini upload start failed (HTTP " .. tostring(initCode) .. "): " .. string.sub(errTxt, 1, 150))
        end
        pcall(function() conn.disconnect() end)
        setProgress(20)

        checkStop()
        if not file.exists() then error("Media file was removed before upload.") end

        local upConn = URL(uploadUrl).openConnection()
        upConn.setConnectTimeout(60000); upConn.setReadTimeout(300000)
        upConn.setRequestMethod("POST"); upConn.setDoOutput(true); upConn.setUseCaches(false)
        pcall(function() upConn.setFixedLengthStreamingMode(fileLen) end)
        upConn.setRequestProperty("Content-Length", tostring(fileLen))
        upConn.setRequestProperty("X-Goog-Upload-Offset", "0")
        upConn.setRequestProperty("X-Goog-Upload-Command", "upload, finalize")

        local out = upConn.getOutputStream()
        local fis = FileInputStream(file)
        local buf = byte[65536]
        local sent = 0
        local n = fis.read(buf)
        while n ~= -1 do
            checkStop()
            out.write(buf, 0, n)
            sent = sent + n
            if fileLen > 0 then setProgress(20 + ((sent / fileLen) * 35)) end
            n = fis.read(buf)
        end
        fis.close(); out.flush(); out.close()

        local upCode = upConn.getResponseCode()
        diag.httpStatus = "Gemini Upload Data -> HTTP " .. tostring(upCode)
        local ins = (upCode >= 200 and upCode < 300) and upConn.getInputStream() or upConn.getErrorStream()
        local upResp = readAllUtf8(ins)
        pcall(function() upConn.disconnect() end)
        if upCode < 200 or upCode >= 300 then
            error("Gemini file upload failed (HTTP " .. tostring(upCode) .. "): " .. string.sub(upResp, 1, 150))
        end

        local okU, parsedU = pcall(cjson.decode, upResp)
        if not okU or not parsedU or not parsedU.file or not parsedU.file.uri then
            error("Could not parse Gemini upload response.")
        end

        local fileUri = parsedU.file.uri
        local fileName = parsedU.file.name
        local mimeType = parsedU.file.mimeType or mime
        local fileState = parsedU.file.state or "ACTIVE"
        setProgress(55)

        local scriptResult = nil
        local okGen, errGen = pcall(function()
            -- Faster 700ms polling while Gemini activates uploaded file
            if fileName and fileState ~= "ACTIVE" then
                for _ = 1, 120 do
                    checkStop()
                    Thread.sleep(700)
                    local gc, gt = httpReq("GET", "https://generativelanguage.googleapis.com/v1beta/" .. fileName .. "?key=" .. apiKey, nil, nil, 25000)
                    if gc == 200 then
                        local okS, infoS = pcall(cjson.decode, gt)
                        if okS and infoS then
                            local st = infoS.state or (infoS.file and infoS.file.state)
                            if st == "ACTIVE" then break end
                            if st == "FAILED" then error("Gemini could not process this media file.") end
                        end
                    end
                end
            end
            setProgress(65)

            local prompt
            if a_lang == "auto" then
                prompt = "Transcribe all spoken words from this media accurately and completely in the exact language spoken, without translating, summarizing, or adding commentary. Output ONLY the clean verbatim transcript."
            elseif a_lang == "roman" then
                prompt = "Transcribe all spoken Urdu words from this media accurately and completely into natural Roman Urdu (Urdu written using English letters). Do NOT translate to English, do NOT summarize, and do NOT add commentary. Output ONLY the Roman Urdu transcript."
            else
                prompt = "Transcribe all spoken words from this media accurately and completely in " .. a_lang_name .. " script without changing, summarizing, or translating any spoken words. Output ONLY the exact verbatim transcription."
            end

            local reqBody = cjson.encode({
                contents = { { parts = { { text = prompt }, { fileData = { mimeType = mimeType, fileUri = fileUri } } } } }
            })

            local lastErr = ""
            for _, modelId in ipairs(freeModels) do
                checkStop()
                local url = "https://generativelanguage.googleapis.com/v1beta/models/" .. modelId .. ":generateContent?key=" .. apiKey
                local code, resp = httpReq("POST", url, { ["Content-Type"] = "application/json; charset=utf-8" }, reqBody, 300000)
                if code == 200 then
                    local pok, data = pcall(cjson.decode, resp)
                    if pok and data and data.candidates and #data.candidates > 0 then
                        local parts = data.candidates[1].content and data.candidates[1].content.parts
                        local sb = {}
                        if parts then
                            for _, p in ipairs(parts) do if p.text then table.insert(sb, p.text) end end
                        end
                        local txtOut = table.concat(sb, ""):gsub("^%s+", ""):gsub("%s+$", "")
                        if txtOut ~= "" then
                            scriptResult = txtOut
                            diag.engineUsed = "Gemini (" .. modelId .. ")"
                            break
                        else
                            lastErr = "No speech detected in this media file."
                            break
                        end
                    else
                        lastErr = "Could not parse Gemini response."
                    end
                elseif code == 400 and resp:lower():find("api key") then
                    error("Invalid Gemini API key. Please check Settings.")
                elseif code == 429 or code == 404 or code == 403 or code == 503 or code == 500 then
                    lastErr = "Gemini service busy or quota reached (HTTP " .. tostring(code) .. ")."
                else
                    lastErr = "Gemini error (HTTP " .. tostring(code) .. "): " .. string.sub(resp, 1, 150)
                    break
                end
            end

            if scriptResult == nil then
                error(lastErr ~= "" and lastErr or "No free Gemini service available right now. Please try again shortly.")
            end
        end)

        if not okGen then
            -- Cleanup remote temp file on error before throwing
            if fileName and fileName ~= "" then
                pcall(httpReq, "DELETE", "https://generativelanguage.googleapis.com/v1beta/" .. fileName .. "?key=" .. apiKey, nil, nil, 15000)
            end
            error(errGen)
        end

        setProgress(95)
        -- Return fileName so caller writes result FIRST and deletes remote file afterwards
        return scriptResult, fileName
    end

    -- Main worker pipeline (STRICT Mode Control)
    local tempExtracted = nil
    local remoteGeminiFileToDelete = nil
    local finalScript = nil

    local okAll, errAll = pcall(function()
        setProgress(5)
        local workPath = a_path
        local workIsVideo = (a_is_video_int == 1)
        local hasGroq = (a_groq_key ~= "")
        local hasGemini = (a_gemini_key ~= "")

        if workIsVideo then
            setProgress(10)
            local extPath, extOk = extractAudioFromVideo(a_path)
            if extOk and extPath then
                tempExtracted = extPath
                workPath = extPath
                workIsVideo = false
            else
                if a_mode == "groq" then
                    error("Could not extract audio from this video for Groq mode. Switch Mode to Auto or Gemini, or try an MP4 video.")
                elseif not hasGemini then
                    error("Could not extract audio from this video format. Add a Gemini API key in Settings or try an MP4 video.")
                end
            end
        end

        local workSize = File(workPath).length()
        local engineOrder = {}

        if a_mode == "groq" then
            if not hasGroq then error("Groq mode is selected, but no Groq API key is saved in Settings.") end
            table.insert(engineOrder, "groq")
        elseif a_mode == "gemini" then
            if not hasGemini then error("Gemini mode is selected, but no Gemini API key is saved in Settings.") end
            table.insert(engineOrder, "gemini")
        else
            -- Auto mode
            if workIsVideo then
                if not hasGemini then error("Gemini API key is required for this video format.") end
                table.insert(engineOrder, "gemini")
            elseif hasGroq and not hasGemini then
                table.insert(engineOrder, "groq")
            elseif hasGemini and not hasGroq then
                table.insert(engineOrder, "gemini")
            elseif a_lang == "roman" or workSize > 24 * 1024 * 1024 then
                table.insert(engineOrder, "gemini")
                table.insert(engineOrder, "groq")
            else
                table.insert(engineOrder, "groq")
                table.insert(engineOrder, "gemini")
            end
        end

        local lastErr = ""
        for _, eng in ipairs(engineOrder) do
            checkStop()
            local okE, resE, remFile = pcall(function()
                if eng == "groq" then
                    return runGroq(workPath, a_groq_key)
                else
                    return runGemini(workPath, workIsVideo, a_gemini_key)
                end
            end)
            if okE and resE and resE ~= "" then
                finalScript = resE
                remoteGeminiFileToDelete = remFile
                break
            else
                lastErr = tostring(resE)
                if lastErr:find("CANCELLED_BY_USER", 1, true) then error("CANCELLED_BY_USER") end
            end
        end

        if not finalScript then
            error(lastErr ~= "" and lastErr or "Transcription failed.")
        end
    end)

    -- Clean up this run's own extracted audio immediately
    if tempExtracted then pcall(function() File(tempExtracted).delete() end) end

    -- Write result immediately so UI displays 100% without waiting for remote cleanup
    if not isSessionStale() or File(a_stop_path).exists() then
        local resObj = {
            runId = a_run_id,
            ok = (okAll and finalScript ~= nil),
            stopped = (not okAll and tostring(errAll):find("CANCELLED_BY_USER", 1, true) ~= nil),
            script = finalScript or "",
            err = okAll and "" or tostring(errAll),
            diag = diag
        }
        writeAtomic(a_res_path, cjson.encode(resObj))
    end

    -- Deferred remote Gemini file deletion (runs silently after UI already got the script)
    if remoteGeminiFileToDelete and remoteGeminiFileToDelete ~= "" and a_gemini_key ~= "" then
        pcall(function()
            local conn = URL("https://generativelanguage.googleapis.com/v1beta/" .. remoteGeminiFileToDelete .. "?key=" .. a_gemini_key).openConnection()
            conn.setConnectTimeout(15000)
            conn.setReadTimeout(15000)
            conn.setRequestMethod("DELETE")
            pcall(function() conn.getResponseCode() end)
            pcall(function() conn.disconnect() end)
        end)
    end
end

-- ================= MEDIA MANAGER DIALOG (FULL SCREEN, BOTTOM LOCKED) =================
showMediaManagerDialog = function(mediaType)
    local isVideo = (mediaType == "video")
    local allItems = loadDeviceMedia(mediaType)
    local tempSelected = nil
    local checkedPos = -1

    local headerTitle = isVideo
        and ("Total Video Files: " .. tostring(#allItems))
        or ("Total Audio Files: " .. tostring(#allItems))

    local mViews = {}
    local mLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",

        {
            TextView,
            id = "countText",
            text = headerTitle,
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 16,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = isVideo and "#6A1B9A" or "#1565C0"
        },

        {
            ListView,
            id = "mediaList",
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            backgroundColor = "#FFFFFF"
        },

        {
            View,
            id = "mgrSpacer",
            layout_width = "fill",
            layout_height = "10dp",
            backgroundColor = "#FAFAFA"
        },

        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "cancelBtn",
                text = "Cancel",
                contentDescription = "Cancel and go back",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 14,
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp",
                layout_marginRight = "6dp"
            },
            {
                Button,
                id = "doneBtn",
                text = "Done",
                contentDescription = "Done, confirm selected file",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 14,
                backgroundColor = "#2E7D32",
                textColor = "#FFFFFF",
                padding = "13dp",
                layout_marginLeft = "6dp"
            }
        }
    }

    local rootView = loadlayout(mLayout, mViews)
    pcall(function() mViews.mgrSpacer.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO) end)

    local dlg = openFullScreenDialog(rootView, true, function()
        stopPreview()
        showBrowseDialog()
    end)

    local function itemLabel(item, checked)
        local prefix = checked and "✅ " or ""
        return prefix .. item.name .. " (" .. item.durationText .. ")"
    end

    local adapterItems = ArrayList()
    if #allItems > 0 then
        for i, item in ipairs(allItems) do
            local isCur = (selectedMedia ~= nil and selectedMedia.path == item.path)
            if isCur then
                checkedPos = i - 1
                tempSelected = item
            end
            adapterItems.add(itemLabel(item, isCur))
        end
    else
        adapterItems.add(isVideo and "No video files found on device storage" or "No audio files found on device storage")
    end

    local adapter = ArrayAdapter(context, android.R.layout.simple_list_item_1, adapterItems)
    mViews.mediaList.setAdapter(adapter)

    mViews.mediaList.setOnItemClickListener(AdapterView.OnItemClickListener({
        onItemClick = function(parent, view, position, id)
            local item = allItems[position + 1]
            if not item then return end

            if checkedPos >= 0 and allItems[checkedPos + 1] then
                adapterItems.set(checkedPos, itemLabel(allItems[checkedPos + 1], false))
            end
            checkedPos = position
            tempSelected = item
            adapterItems.set(position, itemLabel(item, true))
            adapter.notifyDataSetChanged()

            mViews.countText.setText(headerTitle .. " | Selected: " .. item.durationText)

            stopPreview()
            local okP, errP = pcall(function()
                previewPlayer = MediaPlayer()
                previewPlayer.setDataSource(item.path)
                previewPlayer.prepare()
                if item.durationMs <= 0 then
                    local d = previewPlayer.getDuration()
                    if d > 0 then
                        item.durationMs = d
                        item.durationText = formatDurationText(d)
                        adapterItems.set(position, itemLabel(item, true))
                        adapter.notifyDataSetChanged()
                        mViews.countText.setText(headerTitle .. " | Selected: " .. item.durationText)
                    end
                end
                previewPlayer.start()
            end)
            if okP then
                diagState.lastPreview = "OK (" .. item.name .. ")"
            else
                diagState.lastPreview = "Failed: " .. tostring(errP)
                recordError("PreviewPlayer", errP)
            end
        end
    }))

    mViews.doneBtn.onClick = function()
        stopPreview()
        if not tempSelected then
            showToast(isVideo and "Please select a video file first" or "Please select an audio file first")
            return
        end
        selectedMedia = tempSelected
        local tag = isVideo and "Video" or "Audio"
        local msg = "Selected " .. tag .. ": " .. selectedMedia.name .. " (" .. selectedMedia.durationText .. ")"
        updateStatus(msg, msg)
        logDiag("SELECT", tag .. ": " .. selectedMedia.name .. " (" .. selectedMedia.durationText .. ")")
        dlg.dismiss()
    end

    mViews.cancelBtn.onClick = function()
        stopPreview()
        dlg.dismiss()
        showBrowseDialog()
    end

    pcall(function()
        dlg.setOnDismissListener(luajava.createProxy("android.content.DialogInterface$OnDismissListener", {
            onDismiss = function() stopPreview() end
        }))
    end)
end

-- ================= BROWSE MENU (FULL SCREEN, BOTTOM LOCKED) =================
showBrowseDialog = function()
    local bViews = {}
    local bLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = "Browse Media",
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 18,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#1565C0"
        },
        {
            LinearLayout,
            orientation = "vertical",
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            padding = "18dp",
            {
                Button,
                id = "btnAudio",
                text = "Select Audio",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#1565C0",
                textColor = "#FFFFFF",
                padding = "16dp",
                textSize = 15,
                layout_marginBottom = "14dp"
            },
            {
                Button,
                id = "btnVideo",
                text = "Select Video",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#6A1B9A",
                textColor = "#FFFFFF",
                padding = "16dp",
                textSize = 15
            }
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "btnBack",
                text = "Go Back",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp",
                textSize = 14
            }
        }
    }

    local rootView = loadlayout(bLayout, bViews)
    local dlg = openFullScreenDialog(rootView, true)

    bViews.btnAudio.onClick = function() dlg.dismiss(); showMediaManagerDialog("audio") end
    bViews.btnVideo.onClick = function() dlg.dismiss(); showMediaManagerDialog("video") end
    bViews.btnBack.onClick = function() dlg.dismiss() end
end

-- ================= API KEY DIALOG (GROQ & GEMINI SEPARATE) =================
local function showApiKeyDialog(provider)
    local isGroq = (provider == "groq")
    local titleStr = isGroq and "Groq API Key" or "Gemini API Key"
    local currentKey = isGroq and groqApiKey or geminiApiKey

    local kViews = {}
    local kLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = titleStr,
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 18,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = isGroq and "#1565C0" or "#00897B"
        },
        {
            ScrollView,
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            padding = "18dp",
            {
                LinearLayout,
                orientation = "vertical",
                layout_width = "fill",
                layout_height = "wrap",
                {
                    EditText,
                    id = "keyInput",
                    hint = isGroq and "Paste your Groq API key here" or "Paste your Gemini API key here",
                    contentDescription = "Enter " .. titleStr,
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#FFFFFF",
                    padding = "14dp",
                    layout_marginBottom = "12dp"
                },
                {
                    TextView,
                    id = "testStatus",
                    text = (currentKey ~= "") and "Status: API key saved" or "Status: No API key saved",
                    textSize = 14,
                    textColor = "#333333",
                    paddingBottom = "14dp"
                },
                {
                    Button,
                    id = "testBtn",
                    text = "Test Key",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#FF9800",
                    textColor = "#FFFFFF",
                    padding = "14dp"
                }
            }
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "backBtn",
                text = "Go Back",
                layout_width = "0dp",
                layout_weight = "1",
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp",
                layout_marginRight = "6dp"
            },
            {
                Button,
                id = "saveBtn",
                text = "Save",
                layout_width = "0dp",
                layout_weight = "1",
                backgroundColor = "#2E7D32",
                textColor = "#FFFFFF",
                padding = "13dp",
                layout_marginLeft = "6dp"
            }
        }
    }

    local rootView = loadlayout(kLayout, kViews)
    local dlg = openFullScreenDialog(rootView, true, function() showSettingsDialog() end)
    kViews.keyInput.setText(currentKey)

    kViews.testBtn.onClick = function()
        local key = kViews.keyInput.getText().toString():gsub("%s+", "")
        if key == "" then
            kViews.testStatus.setText("Status: Please enter an API key first")
            pcall(function() kViews.testStatus.announceForAccessibility("Please enter an API key first") end)
            return
        end
        kViews.testBtn.setEnabled(false)
        kViews.testStatus.setText("Status: Testing API key...")
        pcall(function() kViews.testStatus.announceForAccessibility("Testing API key, please wait") end)

        local url = isGroq
            and "https://api.groq.com/openai/v1/models"
            or ("https://generativelanguage.googleapis.com/v1beta/models?key=" .. key .. "&pageSize=5")
        local hdrs = isGroq and { ["Authorization"] = "Bearer " .. key } or nil

        Http.get(url, hdrs, function(code, content)
            runOnUi(function()
                kViews.testBtn.setEnabled(true)
                if code == 200 then
                    if isGroq then diagState.groqKeyTest = "Valid (200)" else diagState.geminiKeyTest = "Valid (200)" end
                    logDiag("API_TEST", titleStr .. " valid")
                    kViews.testStatus.setText("Status: Valid API key")
                    kViews.testStatus.setTextColor(0xFF2E7D32)
                    pcall(function() kViews.testStatus.announceForAccessibility("API key is valid") end)
                else
                    local st = "Invalid (HTTP " .. tostring(code) .. ")"
                    if isGroq then diagState.groqKeyTest = st else diagState.geminiKeyTest = st end
                    recordError("API_TEST:" .. titleStr, st)
                    kViews.testStatus.setText("Status: Invalid API key (Error " .. tostring(code) .. ")")
                    kViews.testStatus.setTextColor(0xFFC62828)
                    pcall(function() kViews.testStatus.announceForAccessibility("Invalid API key") end)
                end
            end)
        end)
    end

    kViews.saveBtn.onClick = function()
        local key = kViews.keyInput.getText().toString():gsub("%s+", "")
        if isGroq then
            groqApiKey = key
            prefs.edit().putString("groq_api_key", key).apply()
            pcall(function() File(cacheDir .. "/us_models_groq.json").delete() end)
        else
            geminiApiKey = key
            prefs.edit().putString("gemini_api_key", key).apply()
            pcall(function() File(cacheDir .. "/us_models_gemini.json").delete() end)
        end
        logDiag("SETTINGS", titleStr .. (key ~= "" and " saved" or " cleared"))
        showToast(titleStr .. " saved")
        dlg.dismiss()
        showSettingsDialog()
    end

    kViews.backBtn.onClick = function()
        dlg.dismiss()
        showSettingsDialog()
    end
end

-- ================= CHOICE DIALOG (MODE / LANGUAGE) =================
local function showChoiceDialog(title, items, currentCode, onSelect)
    local cViews = {}
    local cLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = title,
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 17,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#1565C0"
        },
        {
            ListView,
            id = "choiceList",
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            backgroundColor = "#FFFFFF"
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "backBtn",
                text = "Go Back",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp"
            }
        }
    }

    local rootView = loadlayout(cLayout, cViews)
    local dlg = openFullScreenDialog(rootView, true, function() showSettingsDialog() end)

    local arr = ArrayList()
    for _, it in ipairs(items) do
        local prefix = (it.code == currentCode) and "✅ " or ""
        arr.add(prefix .. it.name)
    end
    cViews.choiceList.setAdapter(ArrayAdapter(context, android.R.layout.simple_list_item_1, arr))

    cViews.choiceList.setOnItemClickListener(AdapterView.OnItemClickListener({
        onItemClick = function(parent, view, pos, id)
            local picked = items[pos + 1]
            if picked then
                onSelect(picked)
                dlg.dismiss()
                showSettingsDialog()
            end
        end
    }))

    cViews.backBtn.onClick = function()
        dlg.dismiss()
        showSettingsDialog()
    end
end

-- ================= DESCRIPTION DIALOG =================
local function showDescriptionDialog()
    local dViews = {}
    local dLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = "Description",
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 17,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#1565C0"
        },
        {
            ScrollView,
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            padding = "16dp",
            {
                TextView,
                text = APP_DESCRIPTION,
                textSize = 15,
                textColor = "#111111",
                textIsSelectable = true,
                layout_width = "fill",
                layout_height = "wrap"
            }
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "backBtn",
                text = "Go Back",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp"
            }
        }
    }

    local rootView = loadlayout(dLayout, dViews)
    local dlg = openFullScreenDialog(rootView, true, function() showSettingsDialog() end)

    dViews.backBtn.onClick = function()
        dlg.dismiss()
        showSettingsDialog()
    end
end

-- ================= ERROR REPORT DIALOG =================
local function showErrorReportDialog()
    local reportText = buildDiagnosticReport()
    local eViews = {}
    local eLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = "Error Report",
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 17,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#C62828"
        },
        {
            ScrollView,
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            padding = "12dp",
            {
                TextView,
                id = "reportView",
                text = reportText,
                textSize = 13,
                textColor = "#111111",
                textIsSelectable = true,
                layout_width = "fill",
                layout_height = "wrap"
            }
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "8dp",
            {
                Button,
                id = "copyRepBtn",
                text = "Copy",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#1976D2",
                textColor = "#FFFFFF",
                padding = "12dp",
                layout_marginRight = "4dp"
            },
            {
                Button,
                id = "waRepBtn",
                text = "WhatsApp",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#2E7D32",
                textColor = "#FFFFFF",
                padding = "12dp",
                layout_marginLeft = "2dp",
                layout_marginRight = "2dp"
            },
            {
                Button,
                id = "clearRepBtn",
                text = "Clear",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#EF6C00",
                textColor = "#FFFFFF",
                padding = "12dp",
                layout_marginLeft = "2dp",
                layout_marginRight = "2dp"
            },
            {
                Button,
                id = "backBtn",
                text = "Go Back",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "12dp",
                layout_marginLeft = "4dp"
            }
        }
    }

    local rootView = loadlayout(eLayout, eViews)
    local dlg = openFullScreenDialog(rootView, true, function() showSettingsDialog() end)

    eViews.copyRepBtn.onClick = function()
        if copyToClipboard(APP_NAME .. " Error Report", eViews.reportView.getText().toString()) then
            showToast("Error report copied")
        end
    end

    eViews.waRepBtn.onClick = function()
        openWhatsApp(eViews.reportView.getText().toString())
    end

    eViews.clearRepBtn.onClick = function()
        diagEvents = {}
        diagState.lastError = "No errors recorded"
        pcall(function() File(DIAG_LOG_PATH).delete() end)
        logDiag("DIAG", "Error report log cleared")
        eViews.reportView.setText(buildDiagnosticReport())
        showToast("Error report cleared")
    end

    eViews.backBtn.onClick = function()
        dlg.dismiss()
        showSettingsDialog()
    end
end

-- ================= ABOUT & SUPPORT DIALOG =================
local function showAboutSupportDialog()
    local aViews = {}
    local aLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = "About & Support",
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 17,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#1565C0"
        },
        {
            ScrollView,
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            padding = "18dp",
            {
                LinearLayout,
                orientation = "vertical",
                layout_width = "fill",
                layout_height = "wrap",
                {
                    TextView,
                    text = "Name: " .. APP_NAME .. " (v" .. APP_VERSION .. ")",
                    textSize = 16,
                    typeface = Typeface.DEFAULT_BOLD,
                    textColor = "#111111",
                    paddingBottom = "10dp"
                },
                {
                    TextView,
                    text = "Creator: " .. CREATOR_NAME,
                    textSize = 15,
                    textColor = "#222222",
                    paddingBottom = "10dp"
                },
                {
                    TextView,
                    text = "WhatsApp: " .. WHATSAPP_LOCAL,
                    textSize = 15,
                    textColor = "#2E7D32",
                    typeface = Typeface.DEFAULT_BOLD,
                    paddingBottom = "18dp"
                },
                {
                    Button,
                    id = "copyNumBtn",
                    text = "Copy Number",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#1976D2",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "contactWaBtn",
                    text = "Contact WhatsApp",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#2E7D32",
                    textColor = "#FFFFFF",
                    padding = "13dp"
                }
            }
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "backBtn",
                text = "Go Back",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp"
            }
        }
    }

    local rootView = loadlayout(aLayout, aViews)
    local dlg = openFullScreenDialog(rootView, true, function() showSettingsDialog() end)

    aViews.copyNumBtn.onClick = function()
        if copyToClipboard("WhatsApp Number", WHATSAPP_LOCAL) then
            showToast("Number copied: " .. WHATSAPP_LOCAL)
        end
    end

    aViews.contactWaBtn.onClick = function()
        openWhatsApp("Hello, I need support regarding " .. APP_NAME .. ".")
    end

    aViews.backBtn.onClick = function()
        dlg.dismiss()
        showSettingsDialog()
    end
end

-- ================= SETTINGS MENU (FULL SCREEN, BOTTOM LOCKED) =================
showSettingsDialog = function()
    local sViews = {}
    local groqStatus = (groqApiKey ~= "") and "Saved" or "Not Set"
    local gemStatus = (geminiApiKey ~= "") and "Saved" or "Not Set"

    local sLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",
        {
            TextView,
            text = "Settings",
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 18,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#1565C0"
        },
        {
            ScrollView,
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            padding = "14dp",
            {
                LinearLayout,
                orientation = "vertical",
                layout_width = "fill",
                layout_height = "wrap",
                {
                    Button,
                    id = "btnGroqKey",
                    text = "Groq API Key (" .. groqStatus .. ")",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#1565C0",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "btnGeminiKey",
                    text = "Gemini API Key (" .. gemStatus .. ")",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#00897B",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "btnMode",
                    text = "Mode: " .. labelOf(MODES, selectedMode),
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#5E35B1",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "btnLang",
                    text = "Language: " .. labelOf(LANGUAGES, selectedLang),
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#EF6C00",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "btnDesc",
                    text = "Description",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#0277BD",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "btnErrorReport",
                    text = "Error Report",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#C62828",
                    textColor = "#FFFFFF",
                    padding = "13dp",
                    layout_marginBottom = "10dp"
                },
                {
                    Button,
                    id = "btnAbout",
                    text = "About & Support",
                    layout_width = "fill",
                    layout_height = "wrap",
                    backgroundColor = "#2E7D32",
                    textColor = "#FFFFFF",
                    padding = "13dp"
                }
            }
        },
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            padding = "10dp",
            {
                Button,
                id = "btnBack",
                text = "Go Back",
                layout_width = "fill",
                layout_height = "wrap",
                backgroundColor = "#607D8B",
                textColor = "#FFFFFF",
                padding = "13dp"
            }
        }
    }

    local rootView = loadlayout(sLayout, sViews)
    local dlg = openFullScreenDialog(rootView, true)

    sViews.btnGroqKey.onClick = function() dlg.dismiss(); showApiKeyDialog("groq") end
    sViews.btnGeminiKey.onClick = function() dlg.dismiss(); showApiKeyDialog("gemini") end
    sViews.btnMode.onClick = function()
        dlg.dismiss()
        showChoiceDialog("Select Mode", MODES, selectedMode, function(picked)
            selectedMode = picked.code
            prefs.edit().putString("mode", selectedMode).apply()
            logDiag("SETTINGS", "Mode changed to " .. picked.code)
            showToast("Mode: " .. picked.name)
        end)
    end
    sViews.btnLang.onClick = function()
        dlg.dismiss()
        showChoiceDialog("Select Language", LANGUAGES, selectedLang, function(picked)
            selectedLang = picked.code
            prefs.edit().putString("language", selectedLang).apply()
            logDiag("SETTINGS", "Language changed to " .. picked.code)
            showToast("Language: " .. picked.name)
        end)
    end
    sViews.btnDesc.onClick = function() dlg.dismiss(); showDescriptionDialog() end
    sViews.btnErrorReport.onClick = function() dlg.dismiss(); showErrorReportDialog() end
    sViews.btnAbout.onClick = function() dlg.dismiss(); showAboutSupportDialog() end
    sViews.btnBack.onClick = function() dlg.dismiss() end
end

-- ================= START TRANSCRIPTION (UNIQUE SESSION ID + STRICT MODE) =================
local function startTranscription()
    if isRunning then
        writeStopFlag(activeStopPath)
        updateStatus("Stopping...", "Stopping script generation")
        moveFocusToStatus(nil)
        logDiag("ACTION", "User requested stop (run " .. tostring(activeRunId) .. ")")
        return
    end

    if not selectedMedia or not File(selectedMedia.path).exists() then
        local msg = "Please select an audio or video file using Browse first."
        updateStatus(msg, msg)
        moveFocusToStatus(nil)
        return
    end

    -- Strict key validation before launching worker
    if selectedMode == "groq" and groqApiKey == "" then
        local msg = "Groq mode is selected. Please save your Groq API key in Settings."
        updateStatus(msg, msg)
        showSettingsDialog()
        return
    elseif selectedMode == "gemini" and geminiApiKey == "" then
        local msg = "Gemini mode is selected. Please save your Gemini API key in Settings."
        updateStatus(msg, msg)
        showSettingsDialog()
        return
    elseif groqApiKey == "" and geminiApiKey == "" then
        local msg = "Please add your Groq or Gemini API key in Settings first."
        updateStatus(msg, msg)
        showSettingsDialog()
        return
    end

    -- Unique per-run ID & dedicated IPC files (prevents any cross-run interference)
    pollSessionId = pollSessionId + 1
    local mySession = pollSessionId
    local runId = tostring(System.currentTimeMillis()) .. "_" .. tostring(mySession)
    local runStopPath = cacheDir .. "/us_stop_" .. runId .. ".flag"
    local runProgPath = cacheDir .. "/us_prog_" .. runId .. ".txt"
    local runResPath  = cacheDir .. "/us_res_" .. runId .. ".json"

    activeRunId = runId
    activeStopPath = runStopPath
    activeProgPath = runProgPath
    activeResPath = runResPath
    isRunning = true

    mainViews.genBtn.setText("Stop")
    mainViews.genBtn.setBackgroundColor(0xFFC62828)
    mainViews.browseBtn.setEnabled(false)
    mainViews.settingsBtn.setEnabled(false)

    local mediaCopy = selectedMedia
    local durText = mediaCopy.durationText
    local isVidInt = (mediaCopy.mediaType == "video") and 1 or 0
    local langName = labelOf(LANGUAGES, selectedLang)

    local startMsg = "Generating script, please wait... (" .. durText .. ")"
    updateStatus(startMsg, nil)
    mainHandler.postDelayed(Runnable({
        run = function()
            if isRunning and mySession == pollSessionId then
                moveFocusToStatus("Generating script, please wait.")
            end
        end
    }), 120)

    logDiag("GENERATE", "Run " .. runId .. " started: " .. mediaCopy.mediaType .. " | " .. mediaCopy.name .. " | Mode: " .. selectedMode)

    local launched = false
    if type(thread) == "function" then
        local okT, errT = pcall(function()
            thread(
                isolatedWorkerMain,
                runId, EPOCH_PATH, SESSION_EPOCH,
                mediaCopy.path, isVidInt, durText, selectedLang, langName, selectedMode,
                groqApiKey, geminiApiKey, cacheDir, runStopPath, runProgPath, runResPath
            )
        end)
        if okT then
            launched = true
            diagState.lastWorkerMode = "Isolated LuaThread"
        else
            logDiag("WORKER", "thread() fallback: " .. tostring(errT))
        end
    end

    if not launched then
        local okLT = pcall(function()
            import "com.androlua.LuaThread"
            local lt = LuaThread(context, isolatedWorkerMain, {
                runId, EPOCH_PATH, SESSION_EPOCH,
                mediaCopy.path, isVidInt, durText, selectedLang, langName, selectedMode,
                groqApiKey, geminiApiKey, cacheDir, runStopPath, runProgPath, runResPath
            })
            lt.start()
        end)
        if okLT then
            launched = true
            diagState.lastWorkerMode = "com.androlua.LuaThread"
        end
    end

    if not launched then
        diagState.lastWorkerMode = "Java Thread Fallback"
        Thread(Runnable({
            run = function()
                isolatedWorkerMain(
                    runId, EPOCH_PATH, SESSION_EPOCH,
                    mediaCopy.path, isVidInt, durText, selectedLang, langName, selectedMode,
                    groqApiKey, geminiApiKey, cacheDir, runStopPath, runProgPath, runResPath
                )
            end
        })).start()
    end

    -- Lightweight UI poller dedicated strictly to THIS run's IPC files
    local lastShownPct = 0
    local idleTicks = 0
    local pollFn
    pollFn = function()
        if (not isRunning) or (mySession ~= pollSessionId) then return end

        if File(runResPath).exists() then
            local raw = readTextFile(runResPath)
            cleanupRunIpc(runStopPath, runProgPath, runResPath)
            isRunning = false
            activeRunId = nil
            mainViews.genBtn.setText("Generate Script")
            mainViews.genBtn.setBackgroundColor(0xFF2E7D32)
            mainViews.browseBtn.setEnabled(true)
            mainViews.settingsBtn.setEnabled(true)

            local okJ, res = pcall(cjson.decode, raw or "")
            if okJ and type(res) == "table" then
                if type(res.diag) == "table" then
                    diagState.lastVideoExtract = tostring(res.diag.videoExtract or diagState.lastVideoExtract)
                    diagState.lastModelDiscovery = tostring(res.diag.modelDiscovery or diagState.lastModelDiscovery)
                    diagState.lastEngineUsed = tostring(res.diag.engineUsed or diagState.lastEngineUsed)
                    diagState.lastHttpStatus = tostring(res.diag.httpStatus or diagState.lastHttpStatus)
                end

                if res.stopped then
                    updateStatus("Stopped by user.", "Script generation stopped.")
                    logDiag("GENERATE", "Run " .. runId .. " stopped by user")
                elseif res.ok and res.script and res.script ~= "" then
                    mainViews.scriptEdit.setText(res.script)
                    local charCount = countChars(res.script)
                    mainViews.charCountText.setText("Characters: " .. tostring(charCount))
                    updateStatus(
                        "100% - Script generated successfully (" .. durText .. ")",
                        "100 percent. Script generated successfully."
                    )
                    logDiag("GENERATE", "Run " .. runId .. " success (" .. tostring(charCount) .. " chars) via " .. diagState.lastEngineUsed)
                else
                    local eMsg = tostring(res.err or "Unknown error")
                    recordError("Worker", eMsg)
                    updateStatus("Failed: " .. string.sub(eMsg, 1, 140), "Script generation failed.")
                end
            else
                recordError("WorkerIPC", "Result parse error")
                updateStatus("Failed: Could not read transcription result.", "Script generation failed.")
            end
            return
        end

        local pTxt = readTextFile(runProgPath)
        if pTxt and pTxt ~= "" then
            local pNum, pMsg = pTxt:match("^(%d+)|(.+)$")
            local n = tonumber(pNum)
            if n and n > lastShownPct then
                lastShownPct = n
                idleTicks = 0
                updateStatus(pMsg, tostring(n) .. " percent")
            else
                idleTicks = idleTicks + 1
            end
        else
            idleTicks = idleTicks + 1
        end

        if idleTicks >= 7 and lastShownPct < 90 then
            lastShownPct = (lastShownPct < 5) and 5 or (lastShownPct + 5)
            idleTicks = 0
            updateStatus(
                "Processing: " .. tostring(lastShownPct) .. "% (" .. durText .. ")",
                tostring(lastShownPct) .. " percent"
            )
        end

        mainHandler.postDelayed(Runnable({ run = pollFn }), 500)
    end

    mainHandler.postDelayed(Runnable({ run = pollFn }), 950)
end

-- ================= MAIN SCREEN (CLEAN MIDDLE SPACING + BOTTOM BAR LOCKED) =================
local function showMain()
    local mainLayout = {
        LinearLayout,
        orientation = "vertical",
        layout_width = "fill",
        layout_height = "fill",
        backgroundColor = "#FAFAFA",

        -- Top Centered Name
        {
            TextView,
            id = "titleText",
            text = APP_NAME,
            layout_width = "fill",
            gravity = "center",
            padding = "14dp",
            textSize = 19,
            typeface = Typeface.DEFAULT_BOLD,
            textColor = "#FFFFFF",
            backgroundColor = "#1565C0"
        },

        -- Focusable Status Bar
        {
            TextView,
            id = "statusText",
            text = "Status: Ready. Tap Browse to select an audio or video file.",
            layout_width = "fill",
            gravity = "center",
            padding = "12dp",
            textSize = 14,
            textColor = "#111111",
            backgroundColor = "#E3F2FD",
            focusable = true,
            focusableInTouchMode = true
        },

        -- Upper-Middle Script Box
        {
            LinearLayout,
            orientation = "vertical",
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "3",
            paddingLeft = "12dp",
            paddingRight = "12dp",
            paddingTop = "10dp",
            paddingBottom = "8dp",
            {
                EditText,
                id = "scriptEdit",
                hint = "Your generated script will appear here...",
                contentDescription = "Generated Script Box",
                gravity = "top|left",
                textSize = 15,
                textColor = "#111111",
                backgroundColor = "#FFFFFF",
                padding = "12dp",
                layout_width = "fill",
                layout_height = "fill"
            }
        },

        -- Center Dedicated Bar: Character Count + Copy Button
        {
            LinearLayout,
            orientation = "horizontal",
            gravity = "center_vertical",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#ECEFF1",
            paddingLeft = "14dp",
            paddingRight = "14dp",
            paddingTop = "10dp",
            paddingBottom = "10dp",
            layout_marginLeft = "12dp",
            layout_marginRight = "12dp",
            {
                TextView,
                id = "charCountText",
                text = "Characters: 0",
                textSize = 14,
                textColor = "#222222",
                typeface = Typeface.DEFAULT_BOLD,
                layout_width = "0dp",
                layout_weight = "1"
            },
            {
                Button,
                id = "copyBtn",
                text = "Copy",
                contentDescription = "Copy Script",
                backgroundColor = "#1976D2",
                textColor = "#FFFFFF",
                textSize = 13,
                paddingLeft = "22dp",
                paddingRight = "22dp",
                paddingTop = "10dp",
                paddingBottom = "10dp",
                layout_width = "wrap",
                layout_height = "wrap"
            }
        },

        -- Clear Separation Gap between Middle Area and Bottom 4-Button Bar
        {
            View,
            id = "bottomSpacer",
            layout_width = "fill",
            layout_height = "0dp",
            layout_weight = "1",
            backgroundColor = "#FAFAFA"
        },

        -- Bottom 4-Button Bar Permanently Locked Above Phone Home / Back Bar
        {
            LinearLayout,
            orientation = "horizontal",
            layout_width = "fill",
            layout_height = "wrap",
            backgroundColor = "#263238",
            paddingLeft = "8dp",
            paddingRight = "8dp",
            paddingTop = "10dp",
            paddingBottom = "10dp",
            {
                Button,
                id = "browseBtn",
                text = "Browse",
                contentDescription = "Browse Audio or Video",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#00897B",
                textColor = "#FFFFFF",
                paddingTop = "12dp",
                paddingBottom = "12dp",
                layout_marginRight = "4dp"
            },
            {
                Button,
                id = "genBtn",
                text = "Generate Script",
                contentDescription = "Generate Script",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#2E7D32",
                textColor = "#FFFFFF",
                paddingTop = "12dp",
                paddingBottom = "12dp",
                layout_marginLeft = "2dp",
                layout_marginRight = "2dp"
            },
            {
                Button,
                id = "settingsBtn",
                text = "Settings",
                contentDescription = "Settings",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#546E7A",
                textColor = "#FFFFFF",
                paddingTop = "12dp",
                paddingBottom = "12dp",
                layout_marginLeft = "2dp",
                layout_marginRight = "2dp"
            },
            {
                Button,
                id = "closeBtn",
                text = "Close",
                contentDescription = "Close Extension",
                layout_width = "0dp",
                layout_weight = "1",
                textSize = 11,
                backgroundColor = "#C62828",
                textColor = "#FFFFFF",
                paddingTop = "12dp",
                paddingBottom = "12dp",
                layout_marginLeft = "4dp"
            }
        }
    }

    local rootView = loadlayout(mainLayout, mainViews)

    pcall(function()
        mainViews.bottomSpacer.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO)
    end)

    local dlg = openFullScreenDialog(rootView, false)
    mainDialog = dlg

    pcall(function()
        mainViews.scriptEdit.addTextChangedListener(luajava.createProxy("android.text.TextWatcher", {
            beforeTextChanged = function(s, start, count, after) end,
            onTextChanged = function(s, start, before, count) end,
            afterTextChanged = function(s)
                local txt = tostring(s or "")
                mainViews.charCountText.setText("Characters: " .. tostring(countChars(txt)))
            end
        }))
    end)

    mainViews.copyBtn.onClick = function()
        local txt = mainViews.scriptEdit.getText().toString()
        if txt == "" then
            showToast("No script available to copy")
            announceSR("No script available to copy")
            return
        end
        if copyToClipboard(APP_NAME .. " Script", txt) then
            local msg = "Script copied (" .. tostring(countChars(txt)) .. " characters)"
            showToast(msg)
            announceSR("Script copied")
        end
    end

    mainViews.browseBtn.onClick = function() showBrowseDialog() end
    mainViews.genBtn.onClick = function() startTranscription() end
    mainViews.settingsBtn.onClick = function() showSettingsDialog() end

    mainViews.closeBtn.onClick = function()
        local wasRunning = isRunning
        local stopToWrite = activeStopPath
        stopPreview()
        pollSessionId = pollSessionId + 1
        isRunning = false
        activeRunId = nil
        selectedMedia = nil
        pcall(function() mainViews.scriptEdit.setText("") end)
        pcall(function() mainViews.charCountText.setText("Characters: 0") end)
        diagEvents = {}

        -- Advance epoch so any in-flight thread immediately cancels itself safely
        pcall(function()
            local f = io.open(EPOCH_PATH, "w")
            if f then f:write("CLOSED_" .. tostring(System.currentTimeMillis())); f:close() end
        end)

        if wasRunning then
            writeStopFlag(stopToWrite)
            mainHandler.postDelayed(Runnable({
                run = function() cleanupTempCache(true, 0) end
            }), 1800)
        else
            cleanupTempCache(true, 0)
        end

        dlg.dismiss()
    end
end

showMain()
