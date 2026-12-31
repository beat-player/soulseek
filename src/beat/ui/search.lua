-- Searching Soulseek: the search field, and under it one card that fills the rest of the
-- page. Before a search the panel says how the connection stands; after one it is a tree of the
-- peers that answered, the folders they share matches in, and the files in each. A file downloads
-- from its right-click menu; a folder opens a dialog to choose which of its files to download. Every row that is
-- downloading shows its progress, and a finished folder is added to the library. Only the folders
-- holding a file of a type the settings allow are shown, and only the peers with such a folder.
local wonderland = require("wonderland")
local ui = require("beat-ui")
local measure = require("beat.app.components.helpers.measure")

local files = require("soulseek.beat.ui.files")
local types = require("soulseek.beat.ui.types")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local SCROLL_KEY = "soulseek:results"

---@class beat.SoulseekSearchState
---@field query string
---@field open table<string, boolean> # Peers and folders the user opened or closed, by tree key
---@field scrollMax number
---@field scrollHandler (fun(by: number?, to: number?): table)?
---@field shared table<string, SoulseekFile[]>? # The search's results the peers below were grouped from
---@field peers table<string, beat.SoulseekPeer>
---@field usernames string[] # Sorted
---@field allowed table<string, boolean>? # The file types the peers below were filtered by
---@field shown string[] # The usernames of the peers with a folder shown, sorted

--- One peer's answer grouped by folder once, rather than on every frame it is drawn.
---@class beat.SoulseekPeer
---@field username string
---@field files SoulseekFile[] # The list the peer sent, which is replaced whole when it answers again
---@field folders string[] # Sorted
---@field byFolder table<string, SoulseekFile[]>
---@field keys table<string, string> # Each folder's tree key
---@field bytes table<string, number> # Each folder's size
---@field kinds table<string, table<string, boolean>> # The file types in each folder, by label
---@field shown string[] # The folders holding a file of an allowed type, sorted
---@field shownFiles integer # How many files those folders hold

---@class beat.SoulseekTreeRow
---@field kind "peer"|"folder"|"file"
---@field key string
---@field username string
---@field open boolean?
---@field folder string?
---@field files SoulseekFile[]? # A folder's files
---@field count integer? # A peer's file count, in the folders shown
---@field folders integer? # A peer's folder count, of the folders shown
---@field bytes number? # A folder's size
---@field file SoulseekFile?

---@type beat.PageSurface
local searchPage = {}

---@param app beat.App
---@param page beat.PageInstance
---@return beat.SoulseekSearchState
function searchPage.new(app, page)
	app:focusField("soulseek:search-query")
	app.services.scroll:reset(SCROLL_KEY)
	---@type beat.SoulseekSearchState
	local state = { query = "", open = {}, scrollMax = 0, peers = {}, usernames = {}, shown = {} }
	state.scrollHandler = function(by, to)
		return { type = "scroll", key = SCROLL_KEY, max = state.scrollMax, by = by, to = to }
	end
	return state
end

---@param app beat.App
---@param page beat.PageInstance
---@param message table
---@return boolean?
function searchPage.update(app, page, message)
	local state = page.state --[[@as beat.SoulseekSearchState]]
	local kind = message.type

	if kind == "soulseek:query" then
		state.query = message.value or ""
		app:refresh()
		return true
	elseif kind == "soulseek:submit" then
		if state.query ~= "" then
			state.open = {}
			app.services.scroll:reset(SCROLL_KEY)
			app:act({ type = "soulseek:search", query = state.query })
		end
		return true
	elseif kind == "soulseek:get" then
		if type(message.username) == "string" and type(message.file) == "table" then
			app:act({ type = "soulseek:download", username = message.username, file = message.file })
		end
		return true
	elseif kind == "soulseek:cancel" then
		if type(message.username) == "string" and type(message.files) == "table" then
			app:act({ type = "soulseek:cancelFolder", username = message.username, files = message.files })
		end
		return true
	elseif kind == "soulseek:toggle" then
		if type(message.key) == "string" then
			state.open[message.key] = message.open == true
			app:refresh()
		end
		return true
	elseif kind == "escape" and state.query ~= "" then
		state.query = ""
		app:refresh()
		return true
	end
	return false
end

---@param download beat.SoulseekDownload?
---@return string?
local function statusText(download)
	if download == nil then return nil end
	if download.state == "queued" then
		return download.position and ("Queued #" .. tostring(download.position)) or "Queued"
	elseif download.state == "downloading" then
		local fraction = download.size > 0 and download.received / download.size or 0
		return ("%d%%"):format(math.floor(fraction * 100))
	elseif download.state == "done" then
		return "Downloaded"
	end
	return "Failed"
end

---@param download beat.SoulseekDownload?
---@return boolean
local function active(download)
	return download ~= nil and (download.state == "queued" or download.state == "downloading")
end

--- How far the downloads among `list` have got together, or nil when none of them was downloaded.
---@param service beat.SoulseekService
---@param username string
---@param list SoulseekFile[]
---@return {received: number, size: number, active: boolean, done: integer, count: integer}?
local function progressOf(service, username, list)
	local sum
	for _, file in ipairs(list) do
		local download = service:downloadFor(username, file)
		if download ~= nil then
			sum = sum or { received = 0, size = 0, active = false, done = 0, count = 0 }
			sum.count = sum.count + 1
			sum.size = sum.size + download.size
			if download.state == "done" then
				sum.received = sum.received + download.size
				sum.done = sum.done + 1
			else
				sum.received = sum.received + download.received
			end
			if active(download) then sum.active = true end
		end
	end
	return sum
end

---@param a string
---@param b string
---@return boolean
local function byName(a, b) return a:lower() < b:lower() end

---@param username string
---@param shared SoulseekFile[]
---@return beat.SoulseekPeer
local function groupPeer(username, shared)
	---@type beat.SoulseekPeer
	local peer = {
		username = username,
		files = shared,
		folders = {},
		byFolder = {},
		keys = {},
		bytes = {},
		kinds = {},
		shown = {},
		shownFiles = 0
	}
	for _, file in ipairs(shared) do
		local folder = files.folderOf(file.filename)
		local list = peer.byFolder[folder]
		if list == nil then
			list = {}
			peer.byFolder[folder] = list
			peer.folders[#peer.folders + 1] = folder
			peer.keys[folder] = username .. "\0" .. folder
			peer.bytes[folder] = 0
			peer.kinds[folder] = {}
		end
		list[#list + 1] = file
		peer.bytes[folder] = peer.bytes[folder] + (file.size or 0)
		peer.kinds[folder][types.of(file)] = true
	end
	table.sort(peer.folders, byName)
	return peer
end

--- Picks out the peer's folders holding a file of a type `allowed` allows.
---@param peer beat.SoulseekPeer
---@param allowed table<string, boolean>
local function filterPeer(peer, allowed)
	local shown, count = {}, 0
	for _, folder in ipairs(peer.folders) do
		for label in pairs(peer.kinds[folder] --[[@as table<string, boolean>]]) do
			if types.allows(allowed, label) then
				shown[#shown + 1] = folder
				count = count + #(peer.byFolder[folder] --[[@as SoulseekFile[] ]])
				break
			end
		end
	end
	peer.shown, peer.shownFiles = shown, count
end

--- The peers that answered with a folder shown, sorted by name. Only a peer whose answer is new is
--- grouped again, the names are sorted again only when a peer joins, and the peers are filtered
--- again only when one changed or the allowed types did: peers answer in any order and `pairs` has
--- none, so sorting keeps rows from jumping each frame.
---@param state beat.SoulseekSearchState
---@param shared table<string, SoulseekFile[]>
---@param allowed table<string, boolean>
---@return string[]
local function peersOf(state, shared, allowed)
	if state.shared ~= shared then
		state.shared, state.peers, state.usernames, state.allowed = shared, {}, {}, nil
	end
	local refilter = state.allowed ~= allowed
	local changed = refilter
	local joined = false
	for username, list in pairs(shared) do
		local peer = state.peers[username]
		if peer == nil or peer.files ~= list then
			if peer == nil then
				state.usernames[#state.usernames + 1] = username
				joined = true
			end
			peer = groupPeer(username, list)
			state.peers[username] = peer
			filterPeer(peer, allowed)
			changed = true
		elseif refilter then
			filterPeer(peer, allowed)
		end
	end
	if joined then table.sort(state.usernames, byName) end
	if changed then
		state.allowed = allowed
		local shown = {}
		for _, username in ipairs(state.usernames) do
			if #state.peers[username].shown > 0 then shown[#shown + 1] = username end
		end
		state.shown = shown
	end
	return state.shown
end

--- The tree keys of the folders something was downloaded from.
---@param service beat.SoulseekService
---@return table<string, boolean>
local function downloadedFolders(service)
	local keys = {}
	for _, download in pairs(service.downloads) do
		keys[download.username .. "\0" .. files.folderOf(download.file.filename)] = true
	end
	return keys
end

---@param state beat.SoulseekSearchState
---@param username string
---@return boolean
local function peerOpen(state, username)
	local open = state.open[username]
	if open == nil then return true end
	return open
end

--- A folder opens by itself once something in it is downloaded, so its progress shows.
---@param state beat.SoulseekSearchState
---@param downloaded table<string, boolean>
---@param key string
---@return boolean
local function folderOpen(state, downloaded, key)
	local open = state.open[key]
	if open == nil then return downloaded[key] == true end
	return open
end

--- How many rows each peer takes with its closed branches left out, and how many they all take.
---@param state beat.SoulseekSearchState
---@param downloaded table<string, boolean>
---@param usernames string[]
---@return integer[] counts
---@return integer total
local function rowCounts(state, downloaded, usernames)
	local counts, total = {}, 0
	for at, username in ipairs(usernames) do
		local peer = state.peers[username] --[[@as beat.SoulseekPeer]]
		local count = 1
		if peerOpen(state, username) then
			for _, folder in ipairs(peer.shown) do
				count = count + 1
				if folderOpen(state, downloaded, peer.keys[folder] --[[@as string]]) then
					count = count + #(peer.byFolder[folder] --[[@as SoulseekFile[] ]])
				end
			end
		end
		counts[at] = count
		total = total + count
	end
	return counts, total
end

--- Rows `first` to `last` of the tree: peers by name, then their folders by path, then the files
--- in each folder in the order the peer sent them. Peers and folders wholly outside the range are
--- stepped over by their counts, so only the rows on screen are made.
---@param state beat.SoulseekSearchState
---@param downloaded table<string, boolean>
---@param usernames string[]
---@param counts integer[]
---@param first integer
---@param last integer
---@return beat.SoulseekTreeRow[]
local function visibleRows(state, downloaded, usernames, counts, first, last)
	---@type beat.SoulseekTreeRow[]
	local rows = {}
	local index = 0
	for at, username in ipairs(usernames) do
		if index >= last then break end
		local count = counts[at] --[[@as integer]]
		if index + count < first then
			index = index + count
		else
			local peer = state.peers[username] --[[@as beat.SoulseekPeer]]
			local open = peerOpen(state, username)
			index = index + 1
			if index >= first then
				rows[#rows + 1] = {
					kind = "peer",
					key = username,
					username = username,
					open = open,
					count = peer.shownFiles,
					folders = #peer.shown
				}
			end
			if open then
				for _, folder in ipairs(peer.shown) do
					if index >= last then break end
					local key = peer.keys[folder] --[[@as string]]
					local list = peer.byFolder[folder] --[[@as SoulseekFile[] ]]
					local opened = folderOpen(state, downloaded, key)
					index = index + 1
					if index >= first then
						rows[#rows + 1] = {
							kind = "folder",
							key = key,
							username = username,
							folder = folder,
							open = opened,
							files = list,
							bytes = peer.bytes[folder]
						}
					end
					if opened then
						if index + #list < first then
							index = index + #list
						else
							for _, file in ipairs(list) do
								index = index + 1
								if index > last then break end
								if index >= first then
									rows[#rows + 1] = { kind = "file", key = key .. "\0" .. file.filename, username = username, file = file }
								end
							end
						end
					end
				end
			end
		end
	end
	return rows
end

--- The columns right of each row's name, in the order shown. When the panel is too narrow for
--- them all and a name, they go lowest `keep` first.
local COLUMNS = {
	{ key = "folders", title = "Folders", width = 60, keep = 1 },
	{ key = "files", title = "Files", width = 52, keep = 5 },
	{ key = "size", title = "Size", width = 72, keep = 6 },
	{ key = "bitrate", title = "Bitrate", width = 76, keep = 4 },
	{ key = "length", title = "Length", width = 56, keep = 3 },
	{ key = "type", title = "Type", width = 64, keep = 2 }
}

---@class beat.SoulseekColumn
---@field key string
---@field title string
---@field width number

--- The layout every row and the header share: the columns that fit, the room right of the name,
--- and the name's room once the row's left part is taken.
---@class beat.SoulseekTable
---@field columns beat.SoulseekColumn[]
---@field right number # The columns and the action, each with the gap before it
---@field gap number
---@field pad number
---@field step number # How far each level of the tree is indented
---@field chevron number
---@field icon number
---@field action number

---@param ctx beat.ui.Context
---@param width number
---@return beat.SoulseekTable
local function tableFor(ctx, width)
	local layout = {
		gap = ctx:px(10),
		pad = ctx:px(10),
		step = ctx:px(26),
		chevron = ctx:px(16),
		icon = ctx:px(18),
		action = ctx:px(112)
	}
	-- The deepest row, a file, starts its name two steps and a chevron in.
	local room = width - layout.pad * 2 - layout.step * 2 - layout.chevron - layout.action - layout.gap - ctx:px(160)
	local kept = {}
	for index, column in ipairs(COLUMNS) do kept[index] = column end
	table.sort(kept, function(a, b) return a.keep > b.keep end)
	local used = 0
	local fits = {}
	for _, column in ipairs(kept) do
		local size = ctx:px(column.width) + layout.gap
		if used + size > room then break end
		used = used + size
		fits[column.key] = true
	end
	layout.columns = {}
	for _, column in ipairs(COLUMNS) do
		if fits[column.key] then
			layout.columns[#layout.columns + 1] = { key = column.key, title = column.title, width = ctx:px(column.width) }
		end
	end
	layout.right = used + layout.action + layout.gap
	return layout
end

--- The cells right of a row's name, then its action or a space as wide.
---@param ctx beat.ui.Context
---@param layout beat.SoulseekTable
---@param values table<string, string>
---@param action wonderland.Element?
---@return wonderland.Element[]
local function cells(ctx, layout, values, action)
	local children = {}
	for _, column in ipairs(layout.columns) do
		local value = values[column.key]
		if value ~= nil then
			children[#children + 1] = text(value)
				:style(ctx:s():w(column.width):text(ctx:type("sm")):fg(ctx:color("muted")):ellipsis())
		else
			children[#children + 1] = div():style(sty():w(column.width))
		end
	end
	children[#children + 1] = action or div():style(sty():w(layout.action))
	return children
end

--- The names of the columns, over the rows, each over its column.
---@param ctx beat.ui.Context
---@param layout beat.SoulseekTable
---@param width number
---@param height number
---@return wonderland.Element
local function header(ctx, layout, width, height)
	local function title(value, size)
		return text(value)
			:style(ctx:s():w(size):text(ctx:type("xs")):weight("semibold"):fg(ctx:color("muted")):ellipsis())
	end
	-- A peer's name, the leftmost, starts after its chevron and icon.
	local lead = layout.chevron + layout.gap + layout.icon
	local children = { div():style(sty():w(lead)), title("Name", math.max(0, width - layout.pad * 2 - lead - layout.gap - layout.right)) }
	for _, column in ipairs(layout.columns) do
		children[#children + 1] = title(column.title, column.width)
	end
	children[#children + 1] = div():style(sty():w(layout.action))
	return div()
		:style(sty():row():w(width):h(height):gap(layout.gap):align("center"):pad(0, layout.pad, 0, layout.pad))
		:children(children)
end

---@param ctx beat.ui.Context
---@param width number
---@param height number
---@param title string
---@param progress number?
---@return wonderland.Element
local function labels(ctx, width, height, title, progress)
	local children = {
		text(title):style(ctx:s():w(width):text(ctx:type("base")):weight("semibold"):fg(ctx:color("text")):ellipsis())
	}
	if progress ~= nil then
		children[#children + 1] = ui.progressBar(ctx, { value = progress, width = width, height = ctx:px(3) })
	end
	return div():style(sty():column():w(width):h(height):justify("center"):gap(ctx:px(2))):children(children)
end

---@param ctx beat.ui.Context
---@param row beat.SoulseekTreeRow
---@return wonderland.Element
local function chevron(ctx, row)
	return ui.icon(ctx, { name = row.open and "chevronDown" or "chevronRight", size = ctx:px(16), colour = ctx:color("muted") })
end

--- The space a row is indented by, with a short rounded guide under the chevron of each branch
--- the row sits in. Each level steps by `step` and its chevron is px(16) wide, as in `viewRow`.
---@param ctx beat.ui.Context
---@param width number
---@param height number
---@param depth integer
---@return wonderland.Element
local function guides(ctx, width, height, depth)
	local step, lineWidth, inset = ctx:px(26), ctx:px(2), ctx:px(4)
	local children, cursor = {}, 0
	for level = 0, depth - 1 do
		local x = level * step + (ctx:px(16) - lineWidth) / 2
		children[#children + 1] = div():style(sty():w(x - cursor):h(height))
		children[#children + 1] = div():style(
			sty():w(lineWidth):h(height - inset * 2):radius(lineWidth / 2):bg(ctx:color("border"))
		)
		cursor = x + lineWidth
	end
	return div():style(sty():row():w(width):h(height):align("center")):children(children)
end

---@param ctx beat.ui.Context
---@param width number
---@param height number
---@param indent number
---@param depth integer # How many branches the row sits in, each drawn as a guide in its indent
---@param children wonderland.Element[]
---@param onClick table?
---@param onMenu table? # What a right-click sends
---@return wonderland.Element
local function treeRow(ctx, width, height, indent, depth, children, onClick, onMenu)
	local gap = ctx:px(10)
	local function rowStyle()
		return sty()
			:row():w(width):h(height):gap(gap):align("center"):pad(0, gap, 0, gap)
			:radius(ctx:radius("sm"))
	end
	if depth > 0 then
		-- The guides take the indent less the gap the row puts after them.
		table.insert(children, 1, guides(ctx, indent - gap, height, depth))
	end
	local element = div():style(rowStyle()):hover(rowStyle():bg(ctx:color("hover"))):children(children)
	if onClick ~= nil then element = element:onClick(onClick) end
	if onMenu ~= nil then element = element:onContextMenu(onMenu) end
	return element
end

---@param ctx beat.ui.Context
---@param service beat.SoulseekService
---@param row beat.SoulseekTreeRow
---@param layout beat.SoulseekTable
---@param width number
---@param height number
---@return wonderland.Element
local function viewRow(ctx, service, row, layout, width, height)
	local actionWidth = layout.action
	local step = layout.step
	local toggle = { type = "soulseek:toggle", key = row.key, open = not row.open }
	-- What is left of the row for its name: treeRow pads both ends and puts a gap between
	-- children, then the row's indent, chevron and icon, and the cells right of the name.
	local rowGap, rowPad, chevronSize, iconSize = layout.gap, layout.pad, layout.chevron, layout.icon
	local minimum = ctx:px(40)
	local right = layout.right

	---@param children wonderland.Element[]
	---@param more wonderland.Element[]
	local function append(children, more)
		for _, element in ipairs(more) do children[#children + 1] = element end
		return children
	end

	if row.kind == "peer" then
		local labelWidth = math.max(minimum, width - rowPad * 2 - chevronSize - iconSize - rowGap * 2 - right)
		return treeRow(
			ctx,
			width,
			height,
			0,
			0,
			append(
				{
					chevron(ctx, row),
					ui.icon(ctx, { name = "person", size = iconSize, colour = ctx:color("accent") }),
					labels(ctx, labelWidth, height, row.username)
				},
				cells(ctx, layout, { folders = tostring(row.folders or 0), files = tostring(row.count or 0) })
			),
			toggle
		)
	end

	if row.kind == "folder" then
		local list, folder = assert(row.files), assert(row.folder)
		local kinds, seen = {}, {}
		for _, file in ipairs(list) do
			local kind = files.kind(file)
			if kind ~= nil and not seen[kind] then
				seen[kind] = true
				kinds[#kinds + 1] = kind
			end
		end
		table.sort(kinds)
		local values = {
			files = tostring(#list),
			size = files.formatSize(row.bytes or 0),
			type = #kinds > 0 and table.concat(kinds, ", ") or nil
		}
		local labelWidth =
			math.max(minimum, width - rowPad * 2 - step - chevronSize - iconSize - rowGap * 2 - right)
		local progress = progressOf(service, row.username, list)

		local action
		if progress ~= nil and progress.active then
			action = ui.button(
				ctx,
				{
					label = "Cancel",
					width = actionWidth,
					onClick = { type = "soulseek:cancel", username = row.username, files = list }
				}
			)
		else
			action = ui.button(
				ctx,
				{
					label = "Download",
					width = actionWidth,
					onClick = { type = "open", overlay = "soulseek:folder", username = row.username, folder = folder, files = list }
				}
			)
		end

		local fraction = progress ~= nil and (progress.size > 0 and progress.received / progress.size or 0) or nil
		return treeRow(
			ctx,
			width,
			height,
			step,
			1,
			append(
				{
					chevron(ctx, row),
					ui.icon(ctx, { name = "folder", size = iconSize, colour = ctx:color("muted") }),
					labels(ctx, labelWidth, height, folder ~= "" and files.baseName(folder) or "(top level)", fraction)
				},
				cells(ctx, layout, values, action)
			),
			toggle
		)
	end

	local file = assert(row.file)
	local download = service:downloadFor(row.username, file)
	local status = statusText(download)

	-- A file that is downloading has nothing to offer until it ends.
	local onMenu
	if not active(download) then
		local title = status == "Failed" and "Retry download" or status == "Downloaded" and "Download again" or "Download"
		onMenu = {
			type = "open",
			overlay = "soulseek:menu",
			entries = {
				{
					title = title,
					icon = status == nil and "library" or "repeat",
					message = { type = "soulseek:get", username = row.username, file = file }
				}
			}
		}
	end

	local fraction
	if active(download) then
		---@cast download beat.SoulseekDownload
		fraction = download.size > 0 and download.received / download.size or 0
	end
	local indent = step * 2 + chevronSize
	local labelWidth = math.max(minimum, width - rowPad * 2 - indent - right)
	local action
	if status ~= nil then
		action = text(status)
			:style(ctx:s():w(actionWidth):text(ctx:type("sm")):weight("semibold"):fg(ctx:color("accent")))
	end
	local values = {
		size = files.formatSize(file.size or 0),
		bitrate = files.bitrate(file),
		length = files.length(file),
		type = files.kind(file)
	}
	local children = append(
		{ labels(ctx, labelWidth, height, files.baseName(file.filename), fraction) },
		cells(ctx, layout, values, action)
	)
	return treeRow(ctx, width, height, indent, 2, children, nil, onMenu)
end

--- A title and the lines under it, each line as wide as its own text so the column centres them;
--- Wonderland breaks no lines itself, so the copy is wrapped to the panel here.
---@param app beat.App
---@param ctx beat.ui.Context
---@param width number
---@param height number
---@param title string
---@param copy string
---@return wonderland.Element
local function message(app, ctx, width, height, title, copy)
	local textWidth = math.max(ctx:px(120), math.min(ctx:px(420), width - ctx:space(32)))
	local titleSize, copySize = ctx:type("xl"), ctx:type("sm")
	local function titleStyle() return ctx:s():text(titleSize):weight("bold"):fg(ctx:color("text")) end
	local function copyStyle() return ctx:s():text(copySize):fg(ctx:color("muted")) end

	---@param value string
	---@param style fun(): wonderland.StyleBuilder
	---@param size number
	---@return wonderland.Element
	local function line(value, style, size)
		local natural = measure.width(app, value, style()) or measure.estimate(value, size, 0.55)
		return text(value):style(style():w(math.min(textWidth, math.ceil(natural) + 1)))
	end

	local children = { line(title, titleStyle, titleSize) }
	for _, value in ipairs(measure.wrap(app, copy, copyStyle(), copySize, textWidth, 6)) do
		children[#children + 1] = line(value, copyStyle, copySize)
	end
	return div()
		:style(sty():column():w(width):h(height):align("center"):justify("center"):gap(ctx:px(6)))
		:children(children)
end

--- What the panel says when there is no tree to show: how the connection stands, or that peers
--- are still being asked.
---@param app beat.App
---@param ctx beat.ui.Context
---@param width number
---@param height number
---@param service beat.SoulseekService?
---@param results {query: string}?
---@param hidden integer # How many peers answered with no folder of an allowed file type
---@return wonderland.Element
local function status(app, ctx, width, height, service, results, hidden)
	if service == nil then
		return message(app, ctx, width, height, "Soulseek is not running", "The Soulseek service did not start.")
	elseif not service:hasAccount() then
		return message(
			app,
			ctx,
			width,
			height,
			"Sign in to Soulseek",
			"Enter your Soulseek username and password in the Soulseek card on the Plugins page."
		)
	elseif not service.ready then
		return message(app, ctx, width, height, "Connecting to Soulseek…", "Signing in as " .. service.session.username .. ".")
	elseif results ~= nil then
		return message(
			app,
			ctx,
			width,
			height,
			("Searching for \"%s\"…"):format(results.query),
			hidden > 0
				and ("%d peers answered, with no folder holding the file types chosen in Soulseek's settings."):format(hidden)
				or "Peers answer as they find matching files."
		)
	end

	local running = 0
	for _, download in pairs(service.downloads) do
		if active(download) then running = running + 1 end
	end
	local copy = "Signed in as " .. service.session.username .. ". Search for music shared on Soulseek, then download files or whole folders into your library."
	if running > 0 then copy = copy .. (" %d downloads in progress."):format(running) end
	return message(app, ctx, width, height, "Connected to Soulseek", copy)
end

---@param app beat.App
---@param page beat.PageInstance
---@param window wonderland.RenderWindow
---@return wonderland.Element
function searchPage.view(app, page, window)
	local state = page.state --[[@as beat.SoulseekSearchState]]
	local ctx = app:ui(window)
	local service = app.services["soulseek:service"] --[[@as beat.SoulseekService?]]
	local content = ctx.contentWidth
	local searchButtonWidth = ctx:px(112)
	local fieldWidth = math.max(ctx:px(120), content - searchButtonWidth - ctx:px(10))
	local barHeight = ctx:px(38)
	local gap = ctx:space(12)

	local bar = div()
		:style(sty():row():w(content):h(barHeight):gap(ctx:px(10)):align("center"))
		:children(
			{
				ui.field(
					ctx,
					{
						name = "soulseek:search-query",
						value = state.query,
						width = fieldWidth,
						placeholder = "Search Soulseek",
						oninput = value -> { type = "soulseek:query", value = value },
						onsubmit = || -> { type = "soulseek:submit" }
					}
				),
				ui.button(
					ctx,
					{
						label = "Search",
						variant = "primary",
						icon = "search",
						width = searchButtonWidth,
						onClick = { type = "soulseek:submit" }
					}
				)
			}
		)

	-- The shell pads a page by space(20) above it; the panel takes what is left of the page under
	-- the bar, less space(24) below it, and scrolls its own rows so the bar stays put.
	local bottom = ctx:space(24)
	local panelHeight = math.max(ctx:px(240), ctx.contentHeight - ctx:space(20) - barHeight - gap - bottom)
	local panelPad = ctx:px(8)
	local innerWidth = content - panelPad * 2
	local innerHeight = panelHeight - panelPad * 2
	app.services.scroll:setLimit(app.navigator:key(), math.max(0, ctx:space(20) + barHeight + gap + panelHeight + bottom - ctx.contentHeight))

	local results = service ~= nil and service.ready and service:results() or nil
	local allowed = types.allowed(app.services.settings:plugin("soulseek"))
	local usernames = results ~= nil and peersOf(state, results.files, allowed) or {}

	local body
	if #usernames == 0 then
		state.scrollMax = 0
		local hidden = results ~= nil and #state.usernames or 0
		body = { status(app, ctx, innerWidth, innerHeight, service, results, hidden) }
	else
		---@cast service beat.SoulseekService
		local downloaded = downloadedFolders(service)
		local counts, total = rowCounts(state, downloaded, usernames)
		local layout = tableFor(ctx, innerWidth)
		-- The header and the rule under it stay put over the rows, which scroll in what is left.
		local headerHeight, rule = ctx:px(28), ctx:px(1)
		local listHeight = math.max(0, innerHeight - headerHeight - rule)
		-- Tall enough that a folder's Download button leaves room above and below it, so the
		-- buttons of two folders in a row don't touch.
		local rowHeight = ctx:px(44)
		local fullHeight = total * rowHeight
		local scrollMax = math.max(0, fullHeight - listHeight)
		state.scrollMax = scrollMax
		app.services.scroll:setLimit(SCROLL_KEY, scrollMax)
		local offset = math.min(app.services.scroll:offset(SCROLL_KEY), scrollMax)
		local first, last, top = app.services.scroll.slices(total, 1, rowHeight, offset, listHeight)
		local rows = visibleRows(state, downloaded, usernames, counts, first, last)

		local children = {}
		if top > 0 then children[#children + 1] = div():style(sty():w(innerWidth):h(top)) end
		for _, row in ipairs(rows) do
			children[#children + 1] = viewRow(ctx, service, row, layout, innerWidth, rowHeight)
		end
		local below = fullHeight - top - #rows * rowHeight
		if below > 0 then children[#children + 1] = div():style(sty():w(innerWidth):h(below)) end

		body = {
			header(ctx, layout, innerWidth, headerHeight),
			div():style(sty():w(innerWidth):h(rule):bg(ctx:color("border"))),
			div()
				:style(sty():column():w(innerWidth):h(listHeight)):scroll(offset):onScroll(assert(state.scrollHandler))
				:children(children)
		}
	end

	local panel = ui.card(
		ctx,
		{ children = body, width = content, height = panelHeight, padding = panelPad, gap = 0, radius = "lg" }
	)

	return div():style(sty():column():w(content):h(barHeight + gap + panelHeight + bottom):gap(gap)):children({ bar, panel })
end

return searchPage
