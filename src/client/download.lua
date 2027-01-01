local messages = require("soulseek.protocol.messages")

---@class DownloadListener
---@field onQueued? fun(username: string, file: SoulseekFile, position: integer)
---@field onStarted? fun(username: string, file: SoulseekFile, size: integer)
---@field onProgress? fun(username: string, file: SoulseekFile, received: integer, size: integer)
---@field onFinished? fun(username: string, file: SoulseekFile, path: string)
---@field onFailed? fun(username: string, file: SoulseekFile, reason: string)

local downloadKey = |username, file| -> username .. "\0" .. file.filename
local TIMEOUT_TRANSFER_TIME_SECONDS = 90 -- Only give them a minute and a half to send us the file.

---@param Session SoulseekSession
return function(Session)
    ---@param username string
    ---@param file SoulseekFile
    ---@param path string
    ---@return DownloadListener
    function Session:download(username, file, path)
        local listener = {}
        self.wanted[downloadKey(username, file)] = {username = username, file = file, path = path, listener = listener}

        local conn = self.peers[username]
        if conn then
            conn:push(messages.peer.encode.QueueUpload(file.filename))
        else
            self:requestPeer(messages.connectionType.peer, username) -- We'll queue the upload once we connect to them.
        end

        return listener
    end

    --- Queues up every want we have for a peer we just connected to.
    ---@param conn Connection
    ---@param username string
    function Session:queueWanted(conn, username)
        for _, want in pairs(self.wanted) do
            if want.username == username then
                conn:push(messages.peer.encode.QueueUpload(want.file.filename))
            end
        end
    end

    ---@param username string
    ---@param file SoulseekFile
    function Session:cancelDownload(username, file)
        local key = downloadKey(username, file)
        local want = self.wanted[key]

        if want then
            self.wanted[key] = nil
            want.listener.onFailed?.(username, file, "Cancelled")
            return
        end

        -- Check current transfers.
        for token, transfer in pairs(self.transfers) do
            if transfer.username == username and transfer.filename == file.filename then
                self.transfers[token] = nil
                transfer.listener.onFailed?.(username, file, "Cancelled")
                return
            end
        end

        -- Check current receiving.
        for token, receiving in pairs(self.receiving) do
            if receiving.username == username and receiving.filename == file.filename then
                self.receiving[token].cancelled = true
                self:drop(receiving.conn)
                self.receiving[token] = nil
                return
            end
        end
    end

    ---@param now integer `os.time()`
    function Session:expireTransfers(now)
        for token, transfer in pairs(self.transfers) do
            if now - transfer.receivedAt > TIMEOUT_TRANSFER_TIME_SECONDS then
                self.transfers[token] = nil
                transfer.listener.onFailed?.(transfer.username, {filename = transfer.filename}, "Timed out")
            end
        end
    end

    ---@param conn Connection
    ---@diagnostic disable-next-line: type
    function Session:receiveFile(conn)
        conn.category = nil -- No more messages, just raw bytes

        local transfer, out, received, token

        --- Closes the output file once; safe to call again after the download already ended.
        ---@param status string
        local function close(status)
            if not out then return end
            out:close()
            out = nil
            print(string.format("[slsk] Download of %s from %s %s (%d/%d bytes)", transfer.filename, transfer.username, status, received, transfer.size))
        end

        local finishedCleanly = false
        local function receiveData(_, data)
            if not out then return end -- Already finished, ignore anything trailing.

            local listener = transfer.listener
            data = data:sub(1, transfer.size - received) -- Never write past the expected size.
            if not out:write(data) then
                -- Terminate, we can't write to the file anymore.
                self.receiving[token] = nil
                listener.onFailed?.(transfer.username, {filename = transfer.filename}, "Failed to write to file")
                close("failed")
                self:drop(conn)
                return
            end

            received = received + #data
            listener.onProgress?.(transfer.username, {filename = transfer.filename}, received, transfer.size)
            if received >= transfer.size then
                self.receiving[token] = nil
                listener.onFinished?.(transfer.username, {filename = transfer.filename}, transfer.path)
                finishedCleanly = true
                close("finished")
                self:drop(conn)
            end
        end

        -- Soulseek sends *one* header as the very first bytes, then the rest is just pure file data.
        local header = ""
        conn.onRaw = function(_, data)
            header = header .. data
            if #header < 4 then
                return -- On the off-chance they partially sent the header.
            end

            token = messages.file.readTransferInit(header, 1)
            transfer = self.transfers[token]
            if not transfer then
                print("[slsk] Received file transfer for unknown token " .. token .. ", ignoring.")
                self:drop(conn)
                return
            end

            self.transfers[token] = nil -- No more tracking as a transfer, we got it.
            self.receiving[token] = {username = transfer.username, filename = transfer.filename, conn = conn, cancelled = false, listener = transfer.listener}

            local file, err = io.open(transfer.path, "wb")
            received = 0
            if not file then
                self.receiving[token] = nil
                transfer.listener.onFailed?.(transfer.username, {filename = transfer.filename}, "Failed to open file for writing: " .. tostring(err))
                self:drop(conn)
                return
            end

            out = file

            conn:push(messages.file.writeOffset(0)) -- Start sending the file from the beginning.

            conn.onRaw = receiveData
            transfer.listener.onStarted?.(transfer.username, {filename = transfer.filename}, transfer.size)
            receiveData(conn, header:sub(5)) -- Also completes an empty file right away.
        end

        conn.onDropped = function()
            if not finishedCleanly and transfer and self.receiving[token] then
                local wasCancelled = self.receiving[token]?.cancelled
                self.receiving[token] = nil
                transfer.listener.onFailed?.(transfer.username, {filename = transfer.filename}, wasCancelled and "Cancelled" or "Connection dropped")
            end

            close("ended early") -- No-op if it already finished.
        end
    end

    Session.peerHandlers.TransferRequest = function(self, conn, username, connType, msg)
        if msg.direction ~= messages.direction.upload then return end

        local key = downloadKey(username, {filename = msg.filename})
        local want = self.wanted[key]
        if want then
            -- Promoting this want to a transfer, which is now actually happening
            local listener = want.listener
            self.wanted[key] = nil
            self.transfers[msg.token] = {username = username, filename = msg.filename, size = msg.size or want.file.size, path = want.path, listener = listener, receivedAt = os.time()}
        end

        -- A bit odd, but the last string is only transmitted if we don't recognize this.
        conn:push(messages.peer.encode.TransferResponse(msg.token, want ~= nil, "Cancelled"))
    end

    local function uploadRefused(self, conn, username, connType, msg, name)
        local listener = self.wanted[downloadKey(username, {filename = msg.filename})]?.listener
        if not listener then
            -- Maybe it transferred already, this message doesn't give us a token though so
            -- we'll hae to match on username + filename.
            for token, transfer in pairs(self.transfers) do
                if transfer.username == username and transfer.filename == msg.filename then
                    listener = transfer.listener
                    self.transfers[token] = nil
                    break
                end
            end

            -- Maybe we already started receiving it, but they decide to cancel it.
            if not listener then
                for token, receiving in pairs(self.receiving) do
                    if receiving.username == username and receiving.filename == msg.filename then
                        listener = receiving.listener
                        self.receiving[token].cancelled = true
                        self:drop(receiving.conn)
                        self.receiving[token] = nil
                        return -- No need to call onFailed, we already called it when we dropped the connection.
                    end
                end
            end
        end

        if listener and listener.onFailed then
            listener.onFailed(username, {filename = msg.filename}, msg.reason)
        end

        self.wanted[downloadKey(username, {filename = msg.filename})] = nil
        print(string.format("[slsk] Peer %s (%s) denied upload of %s: %s (%s)", username, connType, msg.filename, msg.reason, name))
    end

    Session.peerHandlers.UploadDenied = function(self, conn, username, connType, msg)
        uploadRefused(self, conn, username, connType, msg, "UploadDenied")
    end
    Session.peerHandlers.UploadFailed = function(self, conn, username, connType, msg)
        msg.reason = msg.reason or "Unknown"
        uploadRefused(self, conn, username, connType, msg, "UploadFailed")
    end

    Session.peerHandlers.PlaceInQueueResponse = function(self, conn, username, connType, msg)
        local want = self.wanted[downloadKey(username, {filename = msg.filename})]
        if want then
            want.listener.onQueued?.(username, want.file, msg.place)
        end

        print(string.format("[slsk] Peer %s (%s) placed us in queue for %s at position %d", username, connType, msg.filename, msg.place))
    end

    -- Our requestPeer() attempt failed for good, directly and through the server, so drop what we wanted from them.
    Session.serverHandlers.CantConnectToPeer = function(self, conn, msg)
        for key, want in pairs(self.wanted) do
            if want.username == msg.username then
                want.listener.onFailed?.(want.username, want.file, "Can't connect to peer")
                self.wanted[key] = nil
            end
        end
    end
end
