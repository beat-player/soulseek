-- All soulseek messages, split per category (server/peer)

local wire = require("beat-soulseek.protocol.wire")
local deflate = require("deflate-sys")
local bit = require("bit")

local messages = {}

---@class SoulseekCategory
---@field codeSize integer bytes used by the message code (4, or 1 for peer init)
---@field codes table<string, integer>
---@field names table<integer, string>
---@field encode table<string, fun(...): string> returns a full framed message
---@field decode table<string, fun(body: string, pos: integer): table>

---@param codeSize integer
---@param codes table<string, integer>
---@return SoulseekCategory
local function category(codeSize, codes)
	local names = {}
	for name, code in pairs(codes) do names[code] = name end
	return { codeSize = codeSize, codes = codes, names = names, encode = {}, decode = {} }
end

--- Server connection messages (u32 codes).
messages.server = category(4, {
	Login = 1,
	SetWaitPort = 2,
	GetPeerAddress = 3,
	ConnectToPeer = 18,
	FileSearch = 26,
	SetStatus = 28,
	SharedFoldersFiles = 35,
	CantConnectToPeer = 1001
})

--- Messages sent first on a fresh peer connection (u8 codes).
messages.peerInit = category(1, {
	PierceFirewall = 0,
	PeerInit = 1
})

--- Peer ("P") connection messages (u32 codes).
messages.peer = category(4, {
	FileSearchResponse = 9,
	TransferRequest = 40,
	TransferResponse = 41,
	QueueUpload = 43,
	PlaceInQueueResponse = 44,
	UploadFailed = 46,
	UploadDenied = 50,
	PlaceInQueueRequest = 51
})

--- Transfer directions used by TransferRequest.
messages.direction = { download = 0, upload = 1 }

--- Connection types used by PeerInit / ConnectToPeer.
messages.connectionType = { peer = "P", file = "F", distributed = "D" }

---@param cat SoulseekCategory
---@param name string
---@param body string
---@return string
local function frame(cat, name, body)
	local code = assert(cat.codes[name], "unknown message " .. name)
	local codeBytes = cat.codeSize == 1 and wire.writeU8(code) or wire.writeU32(code)
	return wire.writeU32(#codeBytes + #body) .. codeBytes .. body
end

--- Try to read one framed message from the start of `buf`.
---@param cat SoulseekCategory
---@param buf string
---@return string? name message name, nil if the frame is incomplete
---@return table? message decoded fields (nil for messages without a decoder)
---@return integer consumed bytes consumed from `buf` (0 if incomplete)
---@return integer? code raw message code
function messages.readFrame(cat, buf)
	if #buf < 4 then return nil, nil, 0 end
	local len = wire.readU32(buf, 1)
	if #buf < 4 + len then return nil, nil, 0 end

	local code, pos
	if cat.codeSize == 1 then
		code, pos = wire.readU8(buf, 5)
	else
		code, pos = wire.readU32(buf, 5)
	end

	local name = cat.names[code] or ("Unknown" .. code)
	local decoder = cat.decode[name]
	local body = buf:sub(pos, 4 + len)
	return name, decoder and decoder(body, 1), 4 + len, code
end

---@param s string
---@param pos integer
---@return string ip
---@return integer pos
local function readIp(s, pos)
	local n, newPos = wire.readU32(s, pos)
	return string.format("%d.%d.%d.%d",
		bit.band(bit.rshift(n, 24), 0xff),
		bit.band(bit.rshift(n, 16), 0xff),
		bit.band(bit.rshift(n, 8), 0xff),
		bit.band(n, 0xff)
	), newPos
end

-- MD5 (needed for the Login hash) ------------------------------------------------------------

local md5Shift = {
	7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
	5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
	4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
	6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
}

---@type integer[64]
local md5K = {}
for i = 0, 63 do
	md5K[i + 1] = bit.tobit(math.floor(math.abs(math.sin(i + 1)) * 0x100000000))
end

---@param msg string
---@return string hex
local function md5(msg)
	local len = #msg
	msg = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. wire.writeU64(len * 8)

	local a0, b0, c0, d0 = 0x67452301, bit.tobit(0xefcdab89), bit.tobit(0x98badcfe), 0x10325476
	local m = {}
	for chunk = 1, #msg, 64 do
		for i = 0, 15 do
			m[i] = bit.tobit(wire.readU32(msg, chunk + i * 4))
		end

		local a, b, c, d = a0, b0, c0, d0
		for i = 0, 63 do
			local f, g ---@type integer, integer
			if i < 16 then
				f, g = bit.bor(bit.band(b, c), bit.band(bit.bnot(b), d)), i
			elseif i < 32 then
				f, g = bit.bor(bit.band(d, b), bit.band(bit.bnot(d), c)), (5 * i + 1) % 16
			elseif i < 48 then
				f, g = bit.bxor(b, c, d), (3 * i + 5) % 16
			else
				f, g = bit.bxor(c, bit.bor(b, bit.bnot(d))), (7 * i) % 16
			end
			f = bit.tobit(f + a + md5K[i + 1] + m[g])
			a, d, c = d, c, b
			b = bit.tobit(b + bit.rol(f, md5Shift[i + 1] --[[@as integer]]))
		end

		a0, b0 = bit.tobit(a0 + a), bit.tobit(b0 + b)
		c0, d0 = bit.tobit(c0 + c), bit.tobit(d0 + d)
	end

	local out = {}
	for _, v in ipairs({ a0, b0, c0, d0 }) do
		out[#out + 1] = bit.tohex(bit.bswap(v))
	end
	return table.concat(out)
end

messages.md5 = md5

-- Server ---------------------------------------------------------------------------------------

local server = messages.server

---@param username string
---@param password string
---@param version? integer client version (default 160)
---@param minorVersion? integer (default 1)
function server.encode.Login(username, password, version, minorVersion)
	return frame(server, "Login",
		wire.writeString(username)
		.. wire.writeString(password)
		.. wire.writeU32(version or 160)
		.. wire.writeString(md5(username .. password))
		.. wire.writeU32(minorVersion or 1))
end

function server.decode.Login(body, pos)
	local success
	success, pos = wire.readBool(body, pos)
	if not success then
		local reason = wire.readString(body, pos)
		return { success = false, reason = reason }
	end

	local greet, ip, hash
	greet, pos = wire.readString(body, pos)
	ip, pos = readIp(body, pos)
	hash, pos = wire.readString(body, pos)
	return { success = true, greet = greet, ip = ip, hash = hash }
end

---@param port integer
function server.encode.SetWaitPort(port)
	return frame(server, "SetWaitPort", wire.writeU32(port))
end

---@param username string
function server.encode.GetPeerAddress(username)
	return frame(server, "GetPeerAddress", wire.writeString(username))
end

function server.decode.GetPeerAddress(body, pos)
	local username, ip, port
	username, pos = wire.readString(body, pos)
	ip, pos = readIp(body, pos)
	port, pos = wire.readU32(body, pos)
	return { username = username, ip = ip, port = port }
end

---@param token integer
---@param username string
---@param connType string one of `messages.connectionType`
function server.encode.ConnectToPeer(token, username, connType)
	return frame(server, "ConnectToPeer",
		wire.writeU32(token) .. wire.writeString(username) .. wire.writeString(connType))
end

function server.decode.ConnectToPeer(body, pos)
	local username, connType, ip, port, token, privileged
	username, pos = wire.readString(body, pos)
	connType, pos = wire.readString(body, pos)
	ip, pos = readIp(body, pos)
	port, pos = wire.readU32(body, pos)
	token, pos = wire.readU32(body, pos)
	privileged, pos = wire.readBool(body, pos)
	return {
		username = username,
		type = connType,
		ip = ip,
		port = port,
		token = token,
		privileged = privileged
	}
end

---@param token integer
---@param query string
function server.encode.FileSearch(token, query)
	return frame(server, "FileSearch", wire.writeU32(token) .. wire.writeString(query))
end

--- Another user searching (relayed by the server).
function server.decode.FileSearch(body, pos)
	local username, token, query
	username, pos = wire.readString(body, pos)
	token, pos = wire.readU32(body, pos)
	query, pos = wire.readString(body, pos)
	return { username = username, token = token, query = query }
end

---@param status integer 0 offline, 1 away, 2 online
function server.encode.SetStatus(status)
	return frame(server, "SetStatus", wire.writeU32(status))
end

---@param dirs integer
---@param files integer
function server.encode.SharedFoldersFiles(dirs, files)
	return frame(server, "SharedFoldersFiles", wire.writeU32(dirs) .. wire.writeU32(files))
end

---@param token integer
---@param username string
function server.encode.CantConnectToPeer(token, username)
	return frame(server, "CantConnectToPeer", wire.writeU32(token) .. wire.writeString(username))
end

function server.decode.CantConnectToPeer(body, pos)
	local token = wire.readU32(body, pos)
	return { token = token }
end

-- Peer init ------------------------------------------------------------------------------------

local peerInit = messages.peerInit

---@param token integer token from the server's ConnectToPeer
function peerInit.encode.PierceFirewall(token)
	return frame(peerInit, "PierceFirewall", wire.writeU32(token))
end

function peerInit.decode.PierceFirewall(body, pos)
	return { token = (wire.readU32(body, pos)) }
end

---@param username string our own username
---@param connType string one of `messages.connectionType`
---@param token? integer (default 0)
function peerInit.encode.PeerInit(username, connType, token)
	return frame(peerInit, "PeerInit",
		wire.writeString(username) .. wire.writeString(connType) .. wire.writeU32(token or 0))
end

function peerInit.decode.PeerInit(body, pos)
	local username, connType, token
	username, pos = wire.readString(body, pos)
	connType, pos = wire.readString(body, pos)
	token, pos = wire.readU32(body, pos)
	return { username = username, type = connType, token = token }
end

-- Peer -----------------------------------------------------------------------------------------

local peer = messages.peer

--- Inflate a zlib body without knowing its decompressed size up front.
---@param data string
---@return string
local function inflate(data)
	local size = math.max(#data * 8, 4096)
	while true do
		local ok, result = pcall(deflate.zlibDecompress, data, size)
		if ok then return result end
		if not tostring(result):find("insufficient space", 1, true) then error(result, 2) end
		size = size * 2
	end
end

---@class SoulseekFile
---@field filename string
---@field size number
---@field extension string
---@field attributes table<integer, integer> 0 bitrate, 1 duration, 2 vbr, 4 sample rate, 5 bit depth

---@param s string
---@param pos integer
---@return SoulseekFile[]
---@return integer pos
local function readFiles(s, pos)
	local count
	count, pos = wire.readU32(s, pos)
	local files = {}
	for i = 1, count do
		local file = { attributes = {} }
		pos = pos + 1 -- unused code byte
		file.filename, pos = wire.readString(s, pos)
		file.size, pos = wire.readU64(s, pos)
		file.extension, pos = wire.readString(s, pos)
		local attrCount
		attrCount, pos = wire.readU32(s, pos)
		for _ = 1, attrCount do
			local code, value
			code, pos = wire.readU32(s, pos)
			value, pos = wire.readU32(s, pos)
			file.attributes[code] = value
		end
		files[i] = file
	end
	return files, pos
end

function peer.decode.FileSearchResponse(body, pos)
	local s = inflate(body:sub(pos))
	local p = 1
	local res = {}
	res.username, p = wire.readString(s, p)
	res.token, p = wire.readU32(s, p)
	res.files, p = readFiles(s, p)
	res.slotFree, p = wire.readBool(s, p)
	res.averageSpeed, p = wire.readU32(s, p)
	res.queueLength, p = wire.readU32(s, p)
	if p + 4 <= #s then
		p = p + 4 -- unused
		res.privateFiles, p = readFiles(s, p)
	else
		res.privateFiles = {}
	end
	return res
end

---@param direction integer one of `messages.direction`
---@param token integer
---@param filename string
---@param size? number only for uploads
function peer.encode.TransferRequest(direction, token, filename, size)
	local body = wire.writeU32(direction) .. wire.writeU32(token) .. wire.writeString(filename)
	if direction == messages.direction.upload then
		body = body .. wire.writeU64(size or 0)
	end
	return frame(peer, "TransferRequest", body)
end

function peer.decode.TransferRequest(body, pos)
	local res = {}
	res.direction, pos = wire.readU32(body, pos)
	res.token, pos = wire.readU32(body, pos)
	res.filename, pos = wire.readString(body, pos)
	if res.direction == messages.direction.upload and pos + 7 <= #body then
		res.size, pos = wire.readU64(body, pos)
	end
	return res
end

---@param token integer
---@param allowed boolean
---@param reason? string only when not allowed
function peer.encode.TransferResponse(token, allowed, reason)
	local body = wire.writeU32(token) .. wire.writeBool(allowed)
	if not allowed then
		body = body .. wire.writeString(reason or "Cancelled")
	end
	return frame(peer, "TransferResponse", body)
end

function peer.decode.TransferResponse(body, pos)
	local res = {}
	res.token, pos = wire.readU32(body, pos)
	res.allowed, pos = wire.readBool(body, pos)
	if res.allowed then
		if pos + 7 <= #body then res.size, pos = wire.readU64(body, pos) end
	elseif pos <= #body then
		res.reason, pos = wire.readString(body, pos)
	end
	return res
end

---@param filename string
function peer.encode.QueueUpload(filename)
	return frame(peer, "QueueUpload", wire.writeString(filename))
end

function peer.decode.PlaceInQueueResponse(body, pos)
	local filename, place
	filename, pos = wire.readString(body, pos)
	place, pos = wire.readU32(body, pos)
	return { filename = filename, place = place }
end

function peer.decode.UploadFailed(body, pos)
	return { filename = (wire.readString(body, pos)) }
end

function peer.decode.UploadDenied(body, pos)
	local filename, reason
	filename, pos = wire.readString(body, pos)
	reason, pos = wire.readString(body, pos)
	return { filename = filename, reason = reason }
end

---@param filename string
function peer.encode.PlaceInQueueRequest(filename)
	return frame(peer, "PlaceInQueueRequest", wire.writeString(filename))
end

-- File ("F") connections are unframed ----------------------------------------------------------

messages.file = {}

--- First thing the uploader sends on an F connection.
---@param s string
---@param pos? integer
---@return integer token
---@return integer pos
function messages.file.readTransferInit(s, pos)
	return wire.readU32(s, pos)
end

--- Sent by the downloader after the token: where to resume from.
---@param offset number
---@return string
function messages.file.writeOffset(offset)
	return wire.writeU64(offset)
end

return messages
