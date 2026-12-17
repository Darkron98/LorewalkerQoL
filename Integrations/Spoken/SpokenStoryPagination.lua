-- Syncs Story Mode messages and text reveal pace to Spoken captions.
-- Ambiguous matches and native Story TTS fall back to Lorewalker's own playback.
local _, addon = ...
local compat = addon.Compat or {}
addon.Compat = compat

local MODE_STORY = 3 -- Lorewalker's Preload.Enum.Mode.Story
local STORY_DIALOGUE_STATE = 1 -- StoryMode_Preload.Enum.PlaybackState.Dialogue
local TICK = 0.05
local MIN_PLAYBACK_INTERVAL_FACTOR = 0.5
local MAX_PLAYBACK_INTERVAL_FACTOR = 2
local elapsed = 0
local storyBox
local originalScheduleAutoProgress
local clip
local sourceText
local messagesRef
local boundaries
local syncing = false
local pendingTimer
local pendingTarget
local pendingSerial = 0

local function IsAddonLoaded(name)
    if _G.C_AddOns and _G.C_AddOns.IsAddOnLoaded then
        return _G.C_AddOns.IsAddOnLoaded(name)
    end
    return _G.IsAddOnLoaded and _G.IsAddOnLoaded(name) or false
end

local function IsStoryModeDialogue()
    local handler = _G.Modes_ModeHandler
    local mode = handler and handler.modes and handler.modes[MODE_STORY]
    local box = _G.LWStoryDialogBox
    return mode and mode.isActive == true and mode.state == STORY_DIALOGUE_STATE
        and box and box.IsShown and box:IsShown()
        and box.IsPlaybackEnabled and box:IsPlaybackEnabled()
        and not box.isTTSPlaying
end

local function IsEligible()
    return storyBox and _G.LWStoryDialogBox == storyBox and IsStoryModeDialogue()
        and type(storyBox.messages) == "table" and #storyBox.messages > 0
        and type(storyBox.messageIndex) == "number"
end

local function CancelPending()
    pendingSerial = pendingSerial + 1
    if pendingTimer and pendingTimer.Cancel then pendingTimer:Cancel() end
    pendingTimer, pendingTarget = nil, nil
end

local function SetPlaybackInterval(state, interval)
    local previousInterval = tonumber(state and state.interval)
    if not previousInterval or previousInterval <= 0 or not interval or interval <= 0 then return end
    local characterProgress = (tonumber(state.elapsed) or 0) / previousInterval
    state.interval = interval
    state.elapsed = characterProgress * interval
end

local function RestoreAdaptivePlayback()
    local state = storyBox and storyBox.textPlaybackState
    local baseInterval = state and state.__lqocBaseInterval
    if not baseInterval then return end
    SetPlaybackInterval(state, baseInterval)
    state.__lqocBaseInterval = nil
    state.__lqocAdaptiveClip = nil
    state.__lqocAdaptivePage = nil
end

local function GetWordTime(caption, wordIndex)
    local word = caption.words and caption.words[wordIndex]
    local totalWeight = tonumber(caption.totalWeight)
    local clipLength = tonumber(caption.clip and caption.clip.length)
    local finish = word and tonumber(word.finish)
    if not totalWeight or totalWeight <= 0 or not clipLength or clipLength <= 0 or not finish then
        return nil
    end
    return finish / totalWeight * clipLength
end

local function StripStoryColorMarkup(text)
    if type(text) ~= "string" then return nil end
    return text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
end

local function AdaptMessages(messages)
    if type(messages) ~= "table" then return nil end
    local adapted = {}
    for index, message in ipairs(messages) do
        local text = StripStoryColorMarkup(message)
        if not text then return nil end
        adapted[index] = { text = text }
    end
    return adapted
end

local function VisibleTextLength(text)
    local plainText = text or ""
    plainText = plainText:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
    plainText = plainText:gsub("|T.-|t", ""):gsub("|A.-|a", "")
    plainText = plainText:gsub("|H.-|h(.-)|h", "%1")
    local utf8Length = _G.strlenutf8
    return type(utf8Length) == "function" and utf8Length(plainText) or #plainText
end

local function ApplyAdaptivePlayback(page, caption)
    if not storyBox or page ~= storyBox.messageIndex then return end
    local state = storyBox.textPlaybackState
    local baseInterval = state and tonumber(state.__lqocBaseInterval or state.interval)
    if not state or not baseInterval or baseInterval <= 0 then return end

    if state.__lqocAdaptiveClip ~= caption.clip or state.__lqocAdaptivePage ~= page then
        RestoreAdaptivePlayback()
        state = storyBox.textPlaybackState
        baseInterval = state and tonumber(state.interval)
        if not state or not baseInterval or baseInterval <= 0 then return end
    elseif state.__lqocAdaptiveClip == caption.clip and state.__lqocAdaptivePage == page then
        return
    end

    local pageStart = page == 1 and 1 or ((boundaries[page - 1] or 0) + 1)
    local pageEnd = boundaries[page] or #caption.words
    if pageStart < 1 or pageEnd < pageStart then return end

    local endTime = GetWordTime(caption, pageEnd)
    local clipLength = tonumber(caption.clip.length)
    local progress = tonumber(caption.progress)
    if not endTime or not clipLength or not progress then return end

    local remainingSpeech = endTime - progress * clipLength
    if remainingSpeech <= 0 then return end
    local textLength = VisibleTextLength(state.text)
    if textLength <= 0 then return end

    local currentCharacter = math.min(math.floor((tonumber(state.elapsed) or 0) / state.interval) + 1, textLength)
    local remainingCharacters = textLength - currentCharacter
    if remainingCharacters <= 0 then return end

    local targetInterval = remainingSpeech / remainingCharacters
    targetInterval = math.max(baseInterval * MIN_PLAYBACK_INTERVAL_FACTOR,
        math.min(baseInterval * MAX_PLAYBACK_INTERVAL_FACTOR, targetInterval))

    state.__lqocBaseInterval = baseInterval
    state.__lqocAdaptiveClip = caption.clip
    state.__lqocAdaptivePage = page
    SetPlaybackInterval(state, targetInterval)
end

local function ClearSync()
    local wasSyncing = syncing
    RestoreAdaptivePlayback()
    CancelPending()
    clip, sourceText, messagesRef, boundaries, syncing, elapsed = nil, nil, nil, nil, false, 0
    if wasSyncing and IsEligible() and storyBox and not storyBox.textPlaybackState then
        storyBox:ScheduleAutoProgress()
    end
end

local function SetMessage(target)
    if target == storyBox.messageIndex or target < 1 or target > #storyBox.messages then return end
    RestoreAdaptivePlayback()
    storyBox.isFinished = false
    storyBox:CancelAutoProgress()
    storyBox:SetMessageToIndex(target)
end

local function RequestMessage(target)
    if target <= (storyBox.messageIndex or 1) then
        CancelPending()
        return
    end
    pendingTarget = math.max(target, pendingTarget or target)
    if pendingTimer then return end

    pendingSerial = pendingSerial + 1
    local serial = pendingSerial
    local expectedClip, expectedSource, expectedMessages = clip, sourceText, messagesRef
    if _G.C_Timer and _G.C_Timer.NewTimer then
        pendingTimer = _G.C_Timer.NewTimer(0, function()
            if serial ~= pendingSerial then return end
            local targetNow = pendingTarget
            pendingTimer, pendingTarget = nil, nil
            if not syncing or clip ~= expectedClip or sourceText ~= expectedSource
                or messagesRef ~= expectedMessages or not IsEligible() then return end
            SetMessage(targetNow or target)
        end)
    else
        SetMessage(pendingTarget)
        CancelPending()
    end
end

local function Follow(_, delta)
    elapsed = elapsed + delta
    if elapsed < TICK then return end
    elapsed = 0

    if not IsEligible() or not IsAddonLoaded("Spoken") then
        ClearSync()
        return
    end

    local spoken = _G.Spoken
    if type(spoken) ~= "table" or type(spoken.GetCaption) ~= "function"
        or type(spoken.SplitCaption) ~= "function" then
        ClearSync()
        return
    end

    local caption = spoken:GetCaption()
    if not caption or not caption.clip or not caption.speaking or not caption.activeWord
        or type(caption.words) ~= "table" then
        ClearSync()
        return
    end

    if caption.clip ~= clip or storyBox.sourceText ~= sourceText or storyBox.messages ~= messagesRef then
        local adapted = AdaptMessages(storyBox.messages)
        local splitCaption = function(text) return spoken:SplitCaption(text) end
        boundaries = adapted and compat.BuildSpokenMessageBoundaries
            and compat.BuildSpokenMessageBoundaries(adapted, caption.clip.text, caption.words, splitCaption)
            or nil
        clip = boundaries and caption.clip or nil
        sourceText = boundaries and storyBox.sourceText or nil
        messagesRef = boundaries and storyBox.messages or nil
    end

    if not (clip == caption.clip and boundaries) then
        ClearSync()
        return
    end

    local target = 1
    for page = 1, #boundaries do
        if caption.activeWord > boundaries[page] then
            target = page + 1
        else
            break
        end
    end

    syncing = true
    storyBox:CancelAutoProgress()
    RequestMessage(target)
    ApplyAdaptivePlayback(target, caption)
end

local driver
function compat.InitializeSpokenStoryPagination()
    if not IsAddonLoaded("Lorewalker") or not IsAddonLoaded("Spoken") then return false end
    if type(_G.Spoken) ~= "table" or type(_G.LWStoryDialogBox) ~= "table"
        or type(compat.BuildSpokenMessageBoundaries) ~= "function" then
        return false
    end

    if storyBox ~= _G.LWStoryDialogBox then
        if storyBox and originalScheduleAutoProgress then
            storyBox.ScheduleAutoProgress = originalScheduleAutoProgress
        end
        storyBox = _G.LWStoryDialogBox
        originalScheduleAutoProgress = storyBox.ScheduleAutoProgress
        if type(originalScheduleAutoProgress) ~= "function"
            or type(storyBox.SetMessageToIndex) ~= "function"
            or type(storyBox.CancelAutoProgress) ~= "function"
            or type(storyBox.IsPlaybackEnabled) ~= "function" then
            storyBox, originalScheduleAutoProgress = nil, nil
            return false
        end

        storyBox.ScheduleAutoProgress = function(self)
            if syncing then
                self:CancelAutoProgress()
                return
            end
            return originalScheduleAutoProgress(self)
        end
    end

    if not driver then
        driver = _G.CreateFrame("Frame")
        driver:SetScript("OnUpdate", Follow)
    end
    return true
end

function compat.DisableSpokenStoryPagination()
    ClearSync()
    if storyBox and originalScheduleAutoProgress then
        storyBox.ScheduleAutoProgress = originalScheduleAutoProgress
    end
    storyBox, originalScheduleAutoProgress = nil, nil
end

addon.RegisterModule("Compat.SpokenStoryPagination", compat.InitializeSpokenStoryPagination)
