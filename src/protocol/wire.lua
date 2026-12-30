-- Soulseek's over-the-wire protocol.

local bit = require("bit")
local wire = {}

---@param n integer
---@return string
function wire.writeU8(n)
	return string.char(bit.band(n, 0xff))
end

---@param n integer
---@return string
function wire.writeU32(n)
	return string.char(
		bit.band(n, 0xff),
		bit.band(bit.rshift(n, 8), 0xff),
		bit.band(bit.rshift(n, 16), 0xff),
		bit.band(bit.rshift(n, 24), 0xff)
	)
end

---@param n number
---@return string
function wire.writeU64(n)
	local lo = n % 0x100000000
	local hi = math.floor(n / 0x100000000)
	return wire.writeU32(lo) .. wire.writeU32(hi)
end

---@param s string
---@param pos? integer
---@return integer value
---@return integer pos
function wire.readU8(s, pos)
	pos = pos or 1
	return s:byte(pos), pos + 1
end

---@param s string
---@param pos? integer
---@return integer value
---@return integer pos
function wire.readU32(s, pos)
	pos = pos or 1
	local a, b, c, d = s:byte(pos, pos + 3)
	return a + b * 0x100 + c * 0x10000 + d * 0x1000000, pos + 4
end

---@param s string
---@param pos? integer
---@return number value
---@return integer pos
function wire.readU64(s, pos)
	pos = pos or 1
	local lo = wire.readU32(s, pos)
	local hi = wire.readU32(s, pos + 4)
	return hi * 0x100000000 + lo, pos + 8
end

---@param s string
---@param pos? integer
---@return string value
---@return integer pos
function wire.readString(s, pos)
    pos = pos or 1
    local len, newPos = wire.readU32(s, pos)
    return s:sub(newPos, newPos + len - 1), newPos + len
end

---@param s string
---@return string
function wire.writeString(s)
    return wire.writeU32(#s) .. s
end

---@param b boolean
---@return string
function wire.writeBool(b)
    return wire.writeU8(b and 1 or 0)
end

---@param s string
---@param pos? integer
---@return boolean value
---@return integer pos
function wire.readBool(s, pos)
    local n, newPos = wire.readU8(s, pos)
    return n ~= 0, newPos
end

return wire
