-- Logging in to the Soulseek server and announcing ourselves.

local messages = require("beat-soulseek.protocol.messages")

---@param Session SoulseekSession
return function(Session)
    --- Runs the login sequence on a freshly opened server connection, erroring if the server refuses us.
    --- Must run inside the connection's `spawn` handler.
    ---@param conn Connection
    function Session:login(conn)
        conn:push(messages.server.encode.Login(self.username, self.password))

        local name, msg = conn:receive() -- Next message must be the login confirmation, otherwise we failed to log in.
        --print("[slsk] server -> " .. name)
        if name ~= "Login" or not msg.success then
            error("Login failed: " .. tostring(msg and msg.reason))
        end

        -- Start listening, we're telling the server we're open for peer connections
        self:listen()
        conn:push(messages.server.encode.SetWaitPort(self.listenPort))
        conn:push(messages.server.encode.SharedFoldersFiles(0, 0))
        conn:push(messages.server.encode.SetStatus(2))

        self.connectAttempts = 0
        if self.onReady then
            self.onReady(self)
        end
    end
end
