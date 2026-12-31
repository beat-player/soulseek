-- Beat service, carries our Session.
local fs = require("fs")
local path = require("path")

local Session = require("soulseek.client.session")
local types = require("soulseek.beat.ui.types")

---@class beat.SoulseekDownload
---@field username string
---@field file SoulseekFile
---@field path string
---@field state "queued"|"downloading"|"done"|"failed"
---@field position integer?
---@field received integer
---@field size integer
---@field error string?
---@field cancelled boolean? the listener cancelled it, so its failure isn't worth a toast
---@field task beat.Task?
---@field group beat.SoulseekDownloadGroup?

--- Files downloaded together into one folder, which is added to the library once all of them end.
---@class beat.SoulseekDownloadGroup
---@field folder string
---@field remaining integer
---@field saved integer

---@class beat.SoulseekService
---@field toast beat.ToastsService
---@field emit fun(message: table)
---@field settings beat.SettingsService
---@field tasks beat.TasksService
---@field session SoulseekSession
---@field ready boolean?
---@field offline boolean? the server was lost and we already told the user so
---@field searchId integer?
---@field downloads table<string, beat.SoulseekDownload>
---@field dirty boolean
local Service = {}
Service.__index = Service
Service.needs = { "toasts", "emit", "settings", "tasks" }

---@param deps { toasts: beat.ToastsService, emit: fun(message: table), settings: beat.SettingsService, tasks: beat.TasksService }
---@return beat.SoulseekService
function Service.new(deps)
    local self = setmetatable({
        toast = deps.toasts,
        emit = deps.emit,
        settings = deps.settings,
        tasks = deps.tasks,
        downloads = {},
        dirty = false
    }, Service)

    local username, password = self:account()
    self.session = Session.new({ username = username, password = password })
    self.session.onReady = function()
        if self.offline then self.toast:show("Reconnected to Soulseek") end
        self.offline = nil
        self.ready = true
        self.dirty = true
    end
    -- Told once per outage; the session keeps retrying by itself.
    self.session.onServerError = function(_, reason)
        self.ready = false
        self.dirty = true
        if self.offline then return end
        self.offline = true
        self.toast:show("Soulseek connection failed, retrying: " .. reason, "error")
    end

    -- It's fine to connect to Soulseek immediately,
    -- there's no risk of ISPs being upset since
    -- there is no file transfer happening yet.
    if self:hasAccount() then self.session:connect() end
    return self
end

--- The username and password the plugin's settings hold, "" for either not entered.
---@return string username
---@return string password
function Service:account()
    local values = self.settings:plugin("soulseek")
    local username, password = values.username, values.password
    return type(username) == "string" and username or "", type(password) == "string" and password or ""
end

--- Whether the session has an account to sign in with.
---@return boolean
function Service:hasAccount()
    return self.session.username ~= "" and self.session.password ~= ""
end

--- Signs in again with the account in settings once a change to it has been saved, so typing a
--- new name doesn't sign in with each letter of it.
function Service:followAccount()
    if self.settings.dirtyAt ~= nil then return end
    local username, password = self:account()
    local session = self.session
    if username == session.username and password == session.password then return end

    session.username, session.password = username, password
    if session.server ~= nil then
        session:drop(session.server)
        session.server = nil
    end
    session.reconnectAt, session.connectAttempts = nil, 0
    self.ready, self.offline, self.dirty = false, nil, true
end

--- Soulseek sends Windows-style paths; the last part of either kind is the file's own name.
---@param filename string
---@return string
local function baseName(filename)
    return filename:match("([^\\/]+)$") or filename
end

--- The results of the current search, live as peers answer, or nil before the first search.
---@return {query: string, startedAt: integer, files: table<string, SoulseekFile[]>}?
function Service:results()
    if self.searchId == nil then return nil end
    return self.session:getSearchResults(self.searchId)
end

---@param username string
---@param file SoulseekFile
---@return beat.SoulseekDownload?
function Service:downloadFor(username, file)
    return self.downloads[username .. "\0" .. file.filename]
end

---@param query string
function Service:search(query)
    if not self.ready then
        self.toast:show("Not connected to Soulseek yet", "error")
        return
    end

    self.searchId = self.session:search(query)
    self.dirty = true
end

---@param download beat.SoulseekDownload
function Service:tell(download)
    self.dirty = true
    if download.task == nil then return end

    local detail
    if download.state == "queued" then
        detail = download.position and ("Queued at #" .. tostring(download.position)) or "Queued"
    else
        detail = "Downloading from " .. download.username
    end

    local progress = download.size > 0 and download.received / download.size or 0
    download.task:update({ detail = detail, progress = progress })
end

--- Downloads `files` from one peer into a folder of the library root named `name`.
---@param username string
---@param files SoulseekFile[]
---@param name string
function Service:downloadFolder(username, files, name)
    if #files == 0 then return end
    local root = self.settings.values.root or "downloads"
    local safe = name:gsub("[<>:\"/\\|?*%c]", "_")
    ---@type beat.SoulseekDownloadGroup
    local group = { folder = path.join(root, safe ~= "" and safe or username), remaining = 0, saved = 0 }
    for _, file in ipairs(files) do
        self:download(username, file, group.folder, group)
    end
end

--- Cancels every download among `files` from one peer that is still queued or downloading.
---@param username string
---@param files SoulseekFile[]
function Service:cancelFolder(username, files)
    for _, file in ipairs(files) do
        local download = self:downloadFor(username, file)
        if download ~= nil and (download.state == "queued" or download.state == "downloading") then
            download.cancelled = true
            self.session:cancelDownload(username, file)
        end
    end
    self.dirty = true
end

---@param group beat.SoulseekDownloadGroup
---@param saved boolean
function Service:settle(group, saved)
    group.remaining = group.remaining - 1
    if saved then group.saved = group.saved + 1 end
    if group.remaining == 0 and group.saved > 0 then
        self.emit({ type = "libraryAddFolder", path = group.folder })
    end
end

---@param username string
---@param file SoulseekFile
---@param folder string?
---@param group beat.SoulseekDownloadGroup?
function Service:download(username, file, folder, group)
    local key = username .. "\0" .. file.filename
    local existing = self.downloads[key]
    if existing ~= nil and (existing.state == "queued" or existing.state == "downloading") then
        self.toast:show("That file is already downloading")
        return
    end

    if folder == nil or folder == "" then
        folder = self.settings.values.root or "downloads"
    end
    folder = path.normalize(folder)
    fs.mkdirAll(folder)

    local name = baseName(file.filename)
    ---@type beat.SoulseekDownload
    local download = {
        username = username,
        file = file,
        path = path.join(folder, name),
        state = "queued",
        received = 0,
        size = file.size or 0,
        group = group,
    }
    if group ~= nil then group.remaining = group.remaining + 1 end
    download.task = self.tasks:start({ title = name, detail = "Queued", progress = 0 })
    self.downloads[key] = download

    local listener = self.session:download(username, file, download.path)
    listener.onQueued = function(_, _, position)
        download.position = position
        self:tell(download)
    end
    listener.onStarted = function(_, _, size)
        download.state = "downloading"
        download.size = size
        self:tell(download)
    end
    listener.onProgress = function(_, _, received, size)
        download.received = received
        download.size = size
        self:tell(download)
    end
    listener.onFinished = function(_, _, filePath)
        download.state = "done"
        download.received = download.size
        self.dirty = true
        if download.task ~= nil then download.task:finish("Saved to " .. filePath) end
        if group ~= nil then
            self:settle(group, true)
        else
            self.emit({ type = "libraryAddFolder", path = folder })
        end
    end
    listener.onFailed = function(_, _, reason)
        download.state = "failed"
        download.error = reason
        self.dirty = true
        if download.task ~= nil then download.task:fail(reason) end
        if not download.cancelled then
            self.toast:show("Could not download " .. name .. ": " .. reason, "error")
        end
        if group ~= nil then self:settle(group, false) end
    end

    self:tell(download)
end

Service.on = {
    ---@param self beat.SoulseekService
    ---@param message beat.Message
    ["soulseek:search"] = function(self, message)
        if type(message.query) ~= "string" or message.query == "" then return end
        self:search(message.query)
    end,

    ---@param self beat.SoulseekService
    ---@param message beat.Message
    ["soulseek:download"] = function(self, message)
        if type(message.username) ~= "string" or type(message.file) ~= "table" then return end
        self:download(message.username, message.file, message.path)
    end,

    ---@param self beat.SoulseekService
    ---@param message beat.Message
    ["soulseek:downloadFolder"] = function(self, message)
        if type(message.username) ~= "string" or type(message.files) ~= "table" or type(message.name) ~= "string" then return end
        self:downloadFolder(message.username, message.files, message.name)
    end,

    ---@param self beat.SoulseekService
    ---@param message beat.Message
    ["soulseek:cancelFolder"] = function(self, message)
        if type(message.username) ~= "string" or type(message.files) ~= "table" then return end
        self:cancelFolder(message.username, message.files)
    end,

    --- Flips one file type in the plugin's settings, which saves it.
    ---@param self beat.SoulseekService
    ---@param message beat.Message
    ["soulseek:fileType"] = function(self, message)
        if type(message.label) ~= "string" or types.DEFAULTS[message.label] == nil then return end
        local allowed = types.allowed(self.settings:plugin("soulseek"))
        self.emit({ type = "pluginSetting", plugin = "soulseek", key = "types", value = types.toggled(allowed, message.label) })
    end,
}

--- Seconds of each step spent pumping connections, so a burst of peers answering a search is spread
--- over frames instead of stalling one.
local POLL_BUDGET = 0.004

--- How soon to step again while peers are talking to us. Beat steps a service that isn't busy once a
--- second, or when input comes in, and a peer takes several round trips to connect and answer.
local NETWORK_TICK = 1 / 30

--- Seconds after a search starts that peers may still be connecting to answer it.
local SEARCH_WINDOW = 60

--- Whether peers are connected, being dialed, or may still answer the current search.
---@return boolean
function Service:talking()
    local session = self.session
    if next(session.pending) ~= nil then return true end
    for _, conn in pairs(session.connections) do
        if conn ~= session.server then return true end
    end
    local results = self:results()
    return results ~= nil and os.time() - results.startedAt < SEARCH_WINDOW
end

--- Pumps the session without blocking, reconnecting if the server dropped us. A redraw is due
--- whenever a callback marked the service dirty.
---@return boolean changed
---@return boolean|number busy
function Service:step()
    self:followAccount()
    if self:hasAccount() then self.session:maintain() end
    -- Signed out with nothing open, there is nothing to wait on.
    local done = true
    if next(self.session.connections) ~= nil or self.session.listener ~= nil then
        done = self.session:poll(0, POLL_BUDGET)
    end

    local changed = self.dirty
    self.dirty = false

    ---@type boolean|number
    local busy = not done
    for _, download in pairs(self.downloads) do
        if download.state == "queued" or download.state == "downloading" then
            busy = true
            break
        end
    end
    if not busy and self:talking() then busy = NETWORK_TICK end
    return changed, busy
end

return Service
