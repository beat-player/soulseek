-- Searching the Soulseek network and collecting the peers' results.

local messages = require("beat-soulseek.protocol.messages")

---@param Session SoulseekSession
return function(Session)
    ---@param query string
    ---@return integer searchId
    function Session:search(query)
        if not self.server then
            error("Not connected to server")
        end

        local searchId = self:token()
        self.searches[searchId] = {query = query, startedAt = os.time(), files = {}, reported = false}
        self.server:push(messages.server.encode.FileSearch(searchId, query))
        return searchId
    end

    --- Fetches the search results for a given search ID, if any. This updates *live* as peers respond.
    ---@param searchId integer
    ---@return {query: string, startedAt: integer, files: table<string, SoulseekFile[]>, reported: boolean?}?
    function Session:getSearchResults(searchId)
        return self.searches[searchId]
    end

    Session.peerHandlers.FileSearchResponse = function(self, conn, username, connType, msg)
        local search = self.searches[msg.token]
        if search then
            search.files[username] = msg.files
        end
    end
end
