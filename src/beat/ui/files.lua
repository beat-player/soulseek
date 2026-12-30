-- What the search page and the folder dialog both say about a shared file: its name, the folder it
-- sits in, and its size.
local files = {}

--- Soulseek sends Windows-style paths; the last part of either kind is the file's own name.
---@param filename string
---@return string
function files.baseName(filename)
	return filename:match("([^\\/]+)$") or filename
end

--- The path of the folder a file is shared in, as the peer wrote it, or "" for a file at the top.
---@param filename string
---@return string
function files.folderOf(filename)
	return filename:match("^(.*)[\\/][^\\/]*$") or ""
end

---@param bytes number
---@return string
function files.formatSize(bytes)
	if bytes >= 1024 * 1024 * 1024 then
		return ("%.1f GB"):format(bytes / (1024 * 1024 * 1024))
	elseif bytes >= 1024 * 1024 then
		return ("%.1f MB"):format(bytes / (1024 * 1024))
	elseif bytes >= 1024 then
		return ("%d KB"):format(math.floor(bytes / 1024))
	end
	return ("%d B"):format(bytes)
end

---@param file SoulseekFile
---@return string?
function files.bitrate(file)
	local value = (file.attributes or {})[0]
	return value ~= nil and (tostring(value) .. " kbps") or nil
end

---@param file SoulseekFile
---@return string?
function files.length(file)
	local seconds = (file.attributes or {})[1]
	return seconds ~= nil and ("%d:%02d"):format(math.floor(seconds / 60), seconds % 60) or nil
end

---@param file SoulseekFile
---@return string?
function files.kind(file)
	return file.extension ~= nil and file.extension ~= "" and file.extension:upper() or nil
end

---@param file SoulseekFile
---@return string
function files.describe(file)
	local parts = { files.formatSize(file.size or 0) }
	for _, part in ipairs({ files.bitrate(file), files.length(file), files.kind(file) }) do
		parts[#parts + 1] = part
	end
	return table.concat(parts, " · ")
end

return files
