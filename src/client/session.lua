-- Soulseek session management, handles all of the server and peer machinery while the actual features are split outside of this file.

local socket = require("socket")
local Connection = require("soulseek.transport.connection")
local messages = require("soulseek.protocol.messages")

---@class SoulseekSession
---@field username string
---@field password string
---@field listenPort integer
---@field server Connection?
---@field connections table<integer, Connection>
---@field connectionsByStream table<any, Connection>
---@field pending table<integer, {username: string, connType: string, dialing: boolean?}>
---@field searches table<integer, {query: string, startedAt: integer, files: table<string, SoulseekFile[]>, reported: boolean?}>
---@field peers table<username, Connection>
---@field wanted table<string, {username: string, file: SoulseekFile, path: string, listener: DownloadListener}> What we *want* to download.
---@field transfers table<integer, {username: string, filename: string, size: integer, path: string, listener: DownloadListener}> What we're waiting on to download.
---@field receiving table<integer, {username: string, filename: string, conn: Connection, cancelled: boolean}> What we're actually downloading.
---@field incomingPeers integer how many peers reached our listen port by themselves
---@field failedDials integer how many peers we tried to reach and couldn't
---@field watcher socket.Watcher
---@field listener socket.tcp.Listener?
---@field listenerId integer?
---@field nextToken integer
---@field reconnectAt integer?
---@field connectAttempts integer
---@field idleCheckedAt integer? `os.time()` of the last `closeIdle` sweep
---@field onReady fun(session: SoulseekSession)
---@field onServerError fun(session: SoulseekSession, reason: string)? the server couldn't be reached or was lost; another attempt is already scheduled
---@field login fun(self: SoulseekSession, conn: Connection)
---@field search fun(self: SoulseekSession, query: string): integer
---@field getSearchResults fun(self: SoulseekSession, searchId: integer): {query: string, startedAt: integer, files: table<string, SoulseekFile[]>, reported: boolean?}?
---@field download fun(self: SoulseekSession, username: string, file: SoulseekFile, path: string): DownloadListener
---@field cancelDownload fun(self: SoulseekSession, username: string, file: SoulseekFile)
---@field queueWanted fun(self: SoulseekSession, conn: Connection, username: string)
---@field receiveFile fun(self: SoulseekSession, conn: Connection)
local Session = {}
Session.__index = Session

--- Seconds a peer connection may stay quiet before `closeIdle` closes it.
local PEER_IDLE = 30

---@type table<string, fun(self: SoulseekSession, conn: Connection, username: string, connType: string, msg: table)>
Session.peerHandlers = {}

---@type table<string, fun(self: SoulseekSession, conn: Connection, msg: table)>
Session.serverHandlers = {}

--- Connection-level server handlers owned by the session itself; run before `serverHandlers`.
---@type table<string, fun(self: SoulseekSession, conn: Connection, msg: table)>
Session.coreServerHandlers = {
    ConnectToPeer = function(self, _, msg)
        self:dialPeer(msg)
    end,
    GetPeerAddress = function(self, _, msg)
        self:dialDirect(msg)
    end,
    -- Our requestPeer() attempt failed for good, directly and through the server.
    CantConnectToPeer = function(self, _, msg)
        self.pending[msg.token] = nil
    end,
}

---@param options {username: string, password: string, port: integer?}
---@return SoulseekSession
function Session.new(options)
    math.randomseed(os.time())

    local self = setmetatable({
        username = options.username,
        password = options.password,
        listenPort = options.port or 2234,
        connections = {},
        connectionsByStream = {},
        pending = {},
        peers = {},
        searches = {},
        wanted = {},
        transfers = {},
        receiving = {},
        incomingPeers = 0,
        failedDials = 0,
        watcher = socket.watch(),
        listenerId = nil,
        nextToken = math.random(1, 2^31),
        reconnectAt = nil,
        connectAttempts = 0
    }, Session)

    return self
end

---@return integer
function Session:token()
    local token = self.nextToken
    self.nextToken = self.nextToken + 1
    return token
end

---@param conn Connection
---@return Connection
function Session:track(conn)
    conn.id = self.watcher:add(conn.stream, conn.connecting and "write" or "read")
    self.connections[conn.id] = conn
    self.connectionsByStream[conn.stream] = conn
    return conn
end

---@param conn Connection
function Session:drop(conn)
    for username, peer in pairs(self.peers) do
        if peer == conn then
            self.peers[username] = nil
            break
        end
    end

    self.watcher:remove(conn.id)
    self.connections[conn.id] = nil
    self.connectionsByStream[conn.stream] = nil
    conn.stream:close()

    if conn.onDropped then conn.onDropped(conn) end
end

function Session:listen()
    if self.listener then return end -- Still open from before we reconnected.
    local listener = assert(socket.tcp.bind("0.0.0.0", self.listenPort))
    assert(listener:setNonBlocking(true))
    self.listener = listener
    self.listenerId = self.watcher:add(listener)
end

---@param connType string
---@param username string
function Session:requestPeer(connType, username)
    local token = self:token()
    self.pending[token] = {username = username, connType = connType}
    self.server:push(messages.server.encode.GetPeerAddress(username))
end

--- Asks the server to have the peer connect to us (or pierce), for when we can't reach them ourselves.
---@param token integer
function Session:requestIndirect(token)
    local pending = self.pending[token]
    if not pending or not self.server then return end
    self.server:push(messages.server.encode.ConnectToPeer(token, pending.username, pending.connType))
end

--- Dials every pending request for a peer whose address the server just told us.
---@param msg table GetPeerAddress message from the server
function Session:dialDirect(msg)
    for token, pending in pairs(self.pending) do
        if pending.username == msg.username and not pending.dialing then
            pending.dialing = true

            if msg.port == 0 or msg.ip == "0.0.0.0" then
                -- Make them connect to us.
                self:requestIndirect(token)
            else
                local hello = messages.peerInit.encode.PeerInit(self.username, pending.connType, token)
                self:dial(msg.ip, msg.port, pending.connType, pending.username, token, hello, function(reason)
                    print(string.format("[slsk] Couldn't dial peer %s (%s) directly: %s", pending.username, pending.connType, reason))
                    self:requestIndirect(token)
                end)
            end
        end
    end
end

--- Opens an outgoing connection to a peer, can be called in the context of either indirect or direct dialing.
---@param ip string
---@param port integer
---@param connType string
---@param username string
---@param token integer
---@param hello string encoded PeerInit or PierceFirewall, goes out once we're connected
---@param onFailed fun(reason: string)
function Session:dial(ip, port, connType, username, token, hello, onFailed)
    local function failed(reason)
        self.failedDials = self.failedDials + 1
        onFailed(tostring(reason))
    end

    local conn, err = Connection.dial(ip, port, messages.peerInit)
    if not conn then
        return failed(err)
    end

    conn.onDialFailed = function(_, reason) failed(reason) end
    conn.onDialed = function()
        -- TODO: See if these are events worth exposing to the user of the session.
        --print(string.format("[slsk] Connected to peer %s (%s)", username, connType))
        if connType == messages.connectionType.file then
            --print(string.format("[slsk] Peer %s (%s) is sending us a file transfer", username, connType))
        end
    end

    self:track(conn):spawn(function(peer)
        peer:push(hello)
        self:promote(peer, connType, username, token)
    end)
end

--- Handles a message from a promoted peer connection.
---@param conn Connection
---@param username string
---@param connType string
---@param name string
---@param msg table
function Session:onPeerMessage(conn, username, connType, name, msg)
    local handler = Session.peerHandlers[name]
    if handler then
        handler(self, conn, username, connType, msg)
    end
end

--- Turns conn into a real peer connection
---@param conn Connection
---@param connType string
---@param username string
---@param token integer
function Session:promote(conn, connType, username, token)
    self.pending[token] = nil
    if connType == messages.connectionType.file then
        if not conn.connecting then
           --print(string.format("[slsk] Peer %s (%s) is sending us a file transfer", username, connType))
        end
        -- We're going to want to treat this as a raw incoming byte stream.
        return self:receiveFile(conn)
    end

    self.peers[username] = conn
    conn.username = username
    conn.category = messages.peer
    if not conn.connecting then
        --print(string.format("[slsk] Connected to peer %s (%s)", username, connType))
    end

    -- Check if we have any wants for this peer and queue them up.
    self:queueWanted(conn, username)

    while true do
        local name, msg = conn:receive()
        self:onPeerMessage(conn, username, connType, name, msg)
    end
end

---@param stream socket.tcp.Stream
function Session:acceptPeer(stream)
    self.incomingPeers = self.incomingPeers + 1
    self:track(Connection.new(stream, messages.peerInit)):spawn(function(conn)
        -- Let's see what they have to say
        local name, msg = conn:receive()

        if name == "PeerInit" then
            -- It's a real peer, so let's start talking to them as an actual peer.
            return self:promote(conn, msg.type, msg.username, msg.token)
        end

        -- They pierced and we probably have a pending request for them, so let's see if we can promote them.
        local pending = name == "PierceFirewall" and self.pending[msg.token]
        if pending then
            return self:promote(conn, pending.connType, pending.username, msg.token)
        end

        -- No idea who they are then, bye.
        self:drop(conn)
    end)
end

--- Dials a peer the server told us about and pierces their firewall.
---@param msg table ConnectToPeer message from the server
function Session:dialPeer(msg)
    -- They couldn't reach us (i.e. we can't listen), the server let us know, so we dial them and pierce.
    --print("[slsk] Server wants us to connect to peer " .. msg.username .. " (" .. msg.type .. ")")

    local hello = messages.peerInit.encode.PierceFirewall(msg.token)
    self:dial(msg.ip, msg.port, msg.type, msg.username, msg.token, hello, function(reason)
        --print("[slsk] Failed to connect to peer " .. msg.username .. " (" .. msg.type .. "): " .. reason)
        if msg.type == messages.connectionType.file then
            -- The uploader couldn't reach our listen port and we can't reach theirs, so they'll fail the upload.
            print(string.format("[slsk] Couldn't open file connection to %s for a transfer: %s", msg.username, reason))
        end
        if self.server then
            self.server:push(messages.server.encode.CantConnectToPeer(msg.token, msg.username))
        end
    end)
end

--- Call this every so often to maintain the session, reconnecting if necessary.
function Session:maintain()
    self:closeIdle()
    if self.server then return end
    if self.reconnectAt and os.time() < self.reconnectAt then return end

    self:connect()
end

--- Closes peer connections that went quiet and that we want nothing more from. Every peer answering
--- a search connects to us and every open connection is polled each step, so they pile up otherwise;
--- a peer reconnects by itself when it has something to say, and we do when we want to download.
--- That includes ones that never got as far as saying who they are, and dials that never settled.
--- File transfers are left to finish or fail by themselves.
function Session:closeIdle()
    local now = os.time()
    if self.idleCheckedAt == now then return end
    self.idleCheckedAt = now

    local wanting = {}
    for _, want in pairs(self.wanted) do wanting[want.username] = true end
    for _, transfer in pairs(self.transfers) do wanting[transfer.username] = true end

    for _, conn in pairs(self.connections) do
        if conn ~= self.server and conn.category and not (conn.username and wanting[conn.username])
            and now - conn.lastActive >= PEER_IDLE then
            local dialing = conn.connecting
            self:drop(conn)
            if dialing and conn.onDialFailed then conn.onDialFailed(conn, "timed out") end
        end
    end
end

--- Prepares the session for a reconnection attempt.
function Session:prepareForReconnect()
    if self.server then
        self:drop(self.server)
        self.server = nil
    end

    self.pending = {} -- All of these are wiped out because we don't know if the peer is still around.
    self.connectAttempts = self.connectAttempts + 1
    -- Connecting blocks until the server answers or gives up, so back off while it keeps failing.
    self.reconnectAt = os.time() + math.min(5 * self.connectAttempts, 60)
end

--- Pumps the connection owning `stream`, dropping it if it died and finishing any pending dial.
---@param stream any
function Session:pumpStream(stream)
    local conn = self.connectionsByStream[stream]
    if not conn then return end

    local dialing = conn.connecting
    local ok, alive, reason = pcall(conn.pump, conn)
    if not ok then
        -- One of its handlers errored, so whatever it was talking to us about is lost and so is the connection.
        print("[slsk] Connection handler failed: " .. tostring(alive))
        alive, reason = false, tostring(alive):match("^[^\n]*")
    end
    if not alive then
        self:drop(conn)
        if conn == self.server then
            --print("[slsk] Lost connection to server: " .. tostring(reason))
            self.server = nil
            self:prepareForReconnect()
            if self.onServerError then self.onServerError(self, tostring(reason)) end
        elseif dialing and conn.onDialFailed then
            conn.onDialFailed(conn, tostring(reason))
        end
    elseif dialing then
        -- Connected, so from now on only wake up for incoming data.
        self.watcher:setInterest(conn.id, "read")
        if conn.onDialed then conn.onDialed(conn) end
    end
end

--- Waits for readable connections and pumps each one, dropping any that died.
---@param timeout integer? milliseconds; nil waits forever, 0 only checks
---@param budget number? seconds to spend pumping before leaving the rest for the next poll, which
--- sees them again as they stay ready; nil pumps them all
---@return boolean done false if the budget ran out with connections still waiting
function Session:poll(timeout, budget)
    local ready, err = self.watcher:wait(timeout)
    if not ready then
        error("Watcher wait failed: " .. tostring(err))
    end

    local deadline = budget and os.clock() + budget
    for _, stream in ipairs(ready) do
        if deadline and os.clock() >= deadline then return false end
        -- Listen for incoming connections
        if self.listener and stream == self.listener then
            while true do
                local peer = self.listener:accept()
                if not peer then break end

                self:acceptPeer(peer)
            end
        else
            self:pumpStream(stream)
        end
    end
    return true
end

--- Connects and logs in to the server.
---@param host string?
---@param port integer?
---@return Connection? server
---@return string? err why the server couldn't be reached
function Session:connect(host, port)
    local ok, stream, err = pcall(socket.tcp.connect, host or "server.slsknet.org", port or 2242)
    if not ok or not stream then
        local reason = tostring(ok and err or stream)
        print("[slsk] Couldn't connect to server: " .. reason)
        self:prepareForReconnect()
        if self.onServerError then self.onServerError(self, reason) end
        return nil, reason
    end
    self.server = self:track(Connection.new(stream, messages.server))

    self.server:spawn(function(conn)
        self:login(conn)

        while true do
            local name, msg = conn:receive()
            --print("[slsk] server -> " .. name)
            local core = Session.coreServerHandlers[name]
            if core then
                core(self, conn, msg)
            end

            local handler = Session.serverHandlers[name]
            if handler then
                handler(self, conn, msg)
            end
        end
    end)

    return self.server
end

-- Set up session features
require("soulseek.client.login")(Session)
require("soulseek.client.search")(Session)
require("soulseek.client.download")(Session)

return Session