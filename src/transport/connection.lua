-- Tons of connections can exist in Soulseek, from servers to peers to file transfers.
-- Our connection abstraction is very generalized on purpose for this reason.

local socket = require("socket")
local messages = require("beat-soulseek.protocol.messages")

-- The socket library only offers connects that wait for the handshake, so `dial` starts one through
-- the same raw layer the library picked for this platform.
local raw = jit.os == "Windows" and require("socket.raw.windows") or require("socket.raw.posix")

---@type table? the library's tcp stream metatable, which has no public constructor
local streamMeta

---@class Connection
---@field stream socket.tcp.Stream
---@field category SoulseekCategory
---@field buffer string
---@field outgoing string
---@field onMessage fun(conn: Connection, name: string, msg: table?)
---@field onRaw fun(conn: Connection, data: string)?
---@field onDialFailed fun(conn: Connection, reason: string)? called when a `dial` handshake fails
---@field onDialed fun(conn: Connection)? called when a `dial` handshake succeeds
---@field onDropped fun(conn: Connection)? called once the session drops this connection
---@field connecting boolean? true while a `dial` handshake is pending; watch for "write" until then
---@field id integer
---@field thread thread?
---@field username string? the peer on the other end, once promoted to a peer connection
---@field lastActive integer `os.time()` this connection last received anything
local Connection = {}
Connection.__index = Connection

---@param stream socket.tcp.Stream
---@param category SoulseekCategory
function Connection.new(stream, category)
    assert(stream:setNonBlocking(true))
    streamMeta = streamMeta or getmetatable(stream)

    return setmetatable({
        stream = stream,
        buffer = "",
        outgoing = "",
        category = category,
        lastActive = os.time()
    }, Connection)
end

--- Starts connecting to `ip:port` and returns right away
---@param ip string dotted-quad IPv4 address
---@param port integer
---@param category SoulseekCategory
---@return Connection?, string?
function Connection.dial(ip, port, category)
    local handle, err = raw.tcp()
    if not handle then return nil, err end

    local ok
    ok, err = raw.setnonblocking(handle, true)
    if ok then
        ok, err = raw.connect(handle, ip, port)
    end

    -- A pending handshake is reported as an error: WSAEWOULDBLOCK on Windows, EINPROGRESS elsewhere.
    if not ok and not (err:find("10035", 1, true) or err:find("in progress", 1, true)) then
        raw.close(handle)
        return nil, err
    end

    local stream = setmetatable({ handle = handle }, assert(streamMeta, "dial needs an open connection first"))
    local conn = Connection.new(stream --[[@as socket.tcp.Stream]], category)
    conn.connecting = true
    return conn
end

--- Runs `handler` as a coroutine that reads this connection's messages in order with `receive()`.
--- It starts right away and is resumed by `pump()` with each decoded message.
---@param handler fun(conn: Connection)
function Connection:spawn(handler)
    local thread = coroutine.create(handler)
    self.thread = thread

    local function resume(...)
        local ok, err = coroutine.resume(thread, ...)
        if not ok then
            error(debug.traceback(thread, err), 0)
        end
    end

    self.onMessage = function(_, name, msg)
        if coroutine.status(thread) == "dead" then return end
        resume(name, msg)
    end
    resume(self)
end

--- Waits for the next message; only callable from inside a `spawn` handler.
---@return string name
---@return table? msg
function Connection:receive()
    return coroutine.yield()
end

--- Writes as much of the outgoing buffer as the socket accepts without blocking.
---@return boolean ok false if the stream errored
---@return string? err why it errored
function Connection:flush()
    if self.connecting then return true end -- Nothing can go out before the handshake is done.

    while self.outgoing ~= "" do
        local written, err = self.stream:writeSome(self.outgoing)
        if not written then
            if err == "would block" then return true end
            return false, err
        end
        if written == 0 then return true end
        self.outgoing = self.outgoing:sub(written + 1)
    end
    return true
end

--- Queues data and tries to send it right away.
---@return boolean ok false if the stream errored (pump() will report it too)
function Connection:push(data)
    self.outgoing = self.outgoing .. data
    return self:flush()
end

---@return boolean ok false once the stream is dead
---@return string? reason why it died
function Connection:pump()
    -- Being woken up while connecting means the handshake settled; the I/O below tells how.
    self.connecting = nil

    local ok, err = self:flush()
    if not ok then return false, err end
    local chunk
    chunk, err = self.stream:readSome(65536)
    if not chunk then
        if err == "would block" then return true end
        return false, err
    end
    if chunk == "" then return false, "connection closed" end
    self.lastActive = os.time()

    if not self.category then
        self.onRaw(self, chunk)
        return true
    end

    self.buffer = self.buffer .. chunk
    while true do
        -- Pump any messages encountered so far
        local name, msg, consumed = messages.readFrame(self.category, self.buffer)
        if consumed == 0 then break end -- No more

        self.buffer = self.buffer:sub(consumed + 1)
        self.onMessage(self, name, msg)

        if not self.category then
            local rest = self.buffer
            self.buffer = ""
            if rest ~= "" then self.onRaw(self, rest) end
            break
        end
    end

    return true
end

return Connection