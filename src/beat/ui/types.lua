-- The file types a shared file is sorted into, and which of them the listener wants. The choice
-- is kept in the plugin's settings: the folder dialog ticks the files of the allowed types, a
-- search shows only the folders holding at least one of them, and the Plugins page card and the
-- dialog both draw the same grid of checkboxes to change it.
local wonderland = require("wonderland")
local ui = require("beat-ui")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local types = {}

--- The label of anything the list below doesn't cover.
types.OTHER = "Other"

--- The types offered, by the extensions each covers, in the order the grid shows them.
types.LIST = {
	{ label = "FLAC", extensions = { "flac" } },
	{ label = "MP3", extensions = { "mp3" } },
	{ label = "M4A", extensions = { "m4a", "mp4", "alac" } },
	{ label = "AAC", extensions = { "aac" } },
	{ label = "OGG", extensions = { "ogg", "oga" } },
	{ label = "Opus", extensions = { "opus" } },
	{ label = "WAV", extensions = { "wav" } },
	{ label = "AIFF", extensions = { "aiff", "aif", "aifc" } },
	{ label = "WMA", extensions = { "wma" } },
	{ label = "APE", extensions = { "ape" } },
	{ label = "WavPack", extensions = { "wv" } },
	{ label = "DSD", extensions = { "dsf", "dff" } },
	{ label = "JPEG", extensions = { "jpg", "jpeg" } },
	{ label = "PNG", extensions = { "png" } },
	{ label = "GIF", extensions = { "gif" } },
	{ label = "BMP", extensions = { "bmp" } },
	{ label = "WebP", extensions = { "webp" } },
	{ label = types.OTHER, extensions = {} }
}

--- Which types are allowed before the listener changes any: all but `OTHER`. Never edited: a
--- change is saved as a new table.
---@type table<string, boolean>
types.DEFAULTS = {}

---@type table<string, string>
local typeByExtension = {}
for _, kind in ipairs(types.LIST) do
	types.DEFAULTS[kind.label] = kind.label ~= types.OTHER
	for _, extension in ipairs(kind.extensions) do typeByExtension[extension] = kind.label end
end

---@param file SoulseekFile
---@return string label
function types.of(file)
	local extension = file.extension
	if extension == nil or extension == "" then extension = file.filename:match("%.([^%.\\/]+)$") or "" end
	return typeByExtension[extension:lower()] or types.OTHER
end

--- The allowed types the plugin's settings hold, by label. The table is the one settings keep, so
--- it is the same table until the choice changes.
---@param values table<string, unknown> # The plugin's settings values
---@return table<string, boolean>
function types.allowed(values)
	local map = values.types
	if type(map) ~= "table" then return types.DEFAULTS end
	return map --[[@as table<string, boolean>]]
end

--- Whether `label` is allowed; a type the saved choice doesn't name yet follows its default.
---@param map table<string, boolean>
---@param label string
---@return boolean
function types.allows(map, label)
	local value = map[label]
	if value == nil then return types.DEFAULTS[label] == true end
	return value == true
end

--- A copy of `map` with `label` flipped, naming every type.
---@param map table<string, boolean>
---@param label string
---@return table<string, boolean>
function types.toggled(map, label)
	local copy = {}
	for _, kind in ipairs(types.LIST) do copy[kind.label] = types.allows(map, kind.label) end
	copy[label] = not copy[label]
	return copy
end

---@param ctx beat.ui.Context
---@param width number
---@return number chipGap
---@return number chipHeight
---@return number chipWidth
---@return integer columns
local function metrics(ctx, width)
	local chipGap, chipHeight, chipWidth = ctx:px(6), ctx:px(28), ctx:px(110)
	local columns = math.max(1, math.floor((width + chipGap) / (chipWidth + chipGap)))
	return chipGap, chipHeight, chipWidth, columns
end

--- How tall the grid is at `width`.
---@param ctx beat.ui.Context
---@param width number
---@return number
function types.gridHeight(ctx, width)
	local chipGap, chipHeight, _, columns = metrics(ctx, width)
	local lines = math.ceil(#types.LIST / columns)
	return lines * chipHeight + (lines - 1) * chipGap
end

--- A checkbox for each type, in as many columns as fit. With `counts` each label says how many
--- files are of its type, and a type with none is drawn muted.
---@param ctx beat.ui.Context
---@param width number
---@param map table<string, boolean>
---@param counts table<string, number>? # How many files are of each type, by label
---@param kind string # The message type a box sends, with the type's `label`
---@return wonderland.Element
function types.grid(ctx, width, map, counts, kind)
	local chipGap, chipHeight, chipWidth, columns = metrics(ctx, width)
	local chipLabelWidth = chipWidth - ctx:px(32) - chipGap
	local chips = {}
	for at, entry in ipairs(types.LIST) do
		local present = counts ~= nil and counts[entry.label] or 0
		local muted = counts ~= nil and present == 0
		chips[at] = div()
			:style(sty():row():w(chipWidth):h(chipHeight):gap(chipGap):align("center"))
			:children(
				{
					ui.checkbox(
						ctx,
						{ checked = types.allows(map, entry.label), onClick = { type = kind, label = entry.label } }
					),
					text(present > 0 and ("%s (%d)"):format(entry.label, present) or entry.label)
						:style(ctx:s():w(chipLabelWidth):text(ctx:type("sm")):fg(ctx:color(muted and "muted" or "text")):ellipsis())
				}
			)
	end
	local lines = {}
	for start = 1, #chips, columns do
		local line = {}
		for at = start, math.min(start + columns - 1, #chips) do line[#line + 1] = chips[at] end
		lines[#lines + 1] = div():style(sty():row():w(width):h(chipHeight):gap(chipGap)):children(line)
	end
	return div():style(sty():column():w(width):h(types.gridHeight(ctx, width)):gap(chipGap)):children(lines)
end

return types
