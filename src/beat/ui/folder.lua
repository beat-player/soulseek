-- The folder download dialog: every file a peer shares in one folder, each with a box that starts
-- ticked, the size of what is ticked, and the button that downloads it into a folder of the library.
-- A drop-down of file types ticks the files of the types it allows when the dialog opens, and ticks
-- or unticks the files of a type when that type changes; each box can still be changed after. The
-- types allowed are kept in the plugin's settings.
local wonderland = require("wonderland")
local ui = require("beat-ui")

local files = require("beat-soulseek.beat.ui.files")
local types = require("beat-soulseek.beat.ui.types")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local SCROLL_KEY = "soulseek:folder-files"

--- The types the plugin's settings allow, by label.
---@param app beat.App
---@return table<string, boolean>
local function allowedTypes(app)
	return types.allowed(app.services.settings:plugin("soulseek"))
end

---@class beat.SoulseekFolderState
---@field username string
---@field folder string
---@field files SoulseekFile[]
---@field selected table<string, boolean> # By filename
---@field types table<string, string> # The type label of each file, by filename
---@field counts table<string, number> # How many files are of each type, by label
---@field filterOpen boolean
---@field scrollMax number
---@field scrollHandler (fun(by: number?, to: number?): table)?

---@type beat.OverlaySurface
local folderDialog = {}

---@param app beat.App
---@param params { username: string, folder: string, files: SoulseekFile[] }
---@return beat.SoulseekFolderState?
function folderDialog.new(app, params)
	if type(params.username) ~= "string" or type(params.files) ~= "table" then return nil end

	local allowed = allowedTypes(app)
	local selected, labels, counts = {}, {}, {}
	for _, file in ipairs(params.files) do
		local label = types.of(file)
		labels[file.filename] = label
		counts[label] = (counts[label] or 0) + 1
		selected[file.filename] = types.allows(allowed, label)
	end

	app.services.scroll:reset(SCROLL_KEY)
	---@type beat.SoulseekFolderState
	local state = {
		username = params.username,
		folder = params.folder or "",
		files = params.files,
		selected = selected,
		types = labels,
		counts = counts,
		filterOpen = false,
		scrollMax = 0
	}
	state.scrollHandler = function(by, to)
		return { type = "scroll", key = SCROLL_KEY, max = state.scrollMax, by = by, to = to }
	end
	return state
end

---@param state beat.SoulseekFolderState
---@return SoulseekFile[] chosen
---@return number bytes
local function chosen(state)
	local list, bytes = {}, 0
	for _, file in ipairs(state.files) do
		if state.selected[file.filename] then
			list[#list + 1] = file
			bytes = bytes + (file.size or 0)
		end
	end
	return list, bytes
end

---@param app beat.App
---@param overlay beat.OverlayInstance
---@param message table
---@return boolean?
function folderDialog.update(app, overlay, message)
	local state = overlay.state --[[@as beat.SoulseekFolderState]]
	local kind = message.type

	if kind == "soulseek:pick" then
		if type(message.filename) == "string" then
			state.selected[message.filename] = not state.selected[message.filename]
			app:refresh()
		end
		return true
	elseif kind == "soulseek:pickAll" then
		local all = #chosen(state) < #state.files
		for _, file in ipairs(state.files) do state.selected[file.filename] = all end
		app:refresh()
		return true
	elseif kind == "soulseek:filterOpen" then
		state.filterOpen = not state.filterOpen
		app:refresh()
		return true
	elseif kind == "soulseek:filterType" then
		local label = message.label
		if type(label) == "string" and types.DEFAULTS[label] ~= nil then
			local allow = not types.allows(allowedTypes(app), label)
			for _, file in ipairs(state.files) do
				if state.types[file.filename] == label then state.selected[file.filename] = allow end
			end
			-- The service saves the change, so the next dialog and the search follow it.
			app:act({ type = "soulseek:fileType", label = label })
			app:refresh()
		end
		return true
	elseif kind == "soulseek:startFolder" then
		local list = chosen(state)
		if #list == 0 then return true end
		local name = files.baseName(state.folder)
		app:act({ type = "soulseek:downloadFolder", username = state.username, files = list, name = name })
		app:close(overlay)
		return true
	end
	return false
end

---@param app beat.App
---@param overlay beat.OverlayInstance
---@param window wonderland.RenderWindow
---@return wonderland.Element
function folderDialog.view(app, overlay, window)
	local state = overlay.state --[[@as beat.SoulseekFolderState]]
	local ctx = app:ui(window)
	local pad = ctx:px(20)
	local gap = ctx:px(14)
	local panelWidth = ctx:panelWidth(560)
	local innerWidth = panelWidth - pad * 2
	local headerHeight, toolbarHeight, footerHeight = ctx:px(44), ctx:px(32), ctx:px(36)

	local list, bytes = chosen(state)
	local count = #state.files

	local header = div()
		:style(sty():column():w(innerWidth):h(headerHeight):gap(ctx:px(2)))
		:children(
			{
				text("Download folder"):style(ctx:s():text(ctx:type("lg")):weight("bold"):fg(ctx:color("text"))),
				text(state.username .. " — " .. files.baseName(state.folder))
					:style(ctx:s():w(innerWidth):text(ctx:type("sm")):fg(ctx:color("muted")):ellipsis())
			}
		)

	local toolGap, boxWidth, filterWidth = ctx:px(6), ctx:px(32), ctx:px(130)
	local countWidth = math.max(ctx:px(40), innerWidth - boxWidth - filterWidth - toolGap * 2)
	local toolbar = div()
		:style(sty():row():w(innerWidth):h(toolbarHeight):gap(toolGap):align("center"))
		:children(
			{
				ui.checkbox(ctx, { checked = #list == count, onClick = { type = "soulseek:pickAll" } }),
				text(("%d of %d files"):format(#list, count))
					:style(ctx:s():w(countWidth):text(ctx:type("sm")):weight("semibold"):fg(ctx:color("text"))),
				ui.button(
					ctx,
					{
						label = "File types",
						icon = state.filterOpen and "chevronDown" or "chevronRight",
						width = filterWidth,
						onClick = { type = "soulseek:filterOpen" }
					}
				)
			}
		)

	-- The drop-down of file types, between the toolbar and the list.
	local filter, filterHeight = nil, 0
	if state.filterOpen then
		local filterPad = ctx:px(10)
		local gridWidth = innerWidth - filterPad * 2
		filterHeight = filterPad * 2 + types.gridHeight(ctx, gridWidth)
		filter = div()
			:style(
				sty()
					:column():w(innerWidth):h(filterHeight):pad(filterPad - ctx:px(1)):radius(ctx:radius("md"))
					:bg(ctx:color("menu")):border(ctx:px(1), ctx:color("border"))
			):children({ types.grid(ctx, gridWidth, allowedTypes(app), state.counts, "soulseek:filterType") })
	end

	-- The list is as tall as its rows up to what the window has room for, and scrolls past that.
	local rowHeight = ctx:px(44)
	local fixed = pad * 2 + headerHeight + toolbarHeight + footerHeight + gap * 3
	if filter ~= nil then fixed = fixed + filterHeight + gap end
	local listMax = math.max(rowHeight * 2, math.min(ctx:px(380), window.height - fixed - ctx:px(48)))
	local fullHeight = count * rowHeight
	local listHeight = math.min(fullHeight, listMax)
	local scrollMax = math.max(0, fullHeight - listHeight)
	state.scrollMax = scrollMax
	app.services.scroll:setLimit(SCROLL_KEY, scrollMax)
	local offset = math.min(app.services.scroll:offset(SCROLL_KEY), scrollMax)
	local first, last, top = app.services.scroll.slices(count, 1, rowHeight, offset, listHeight)

	-- Widths are given outright: a `wrel(1.0)` child is as wide as the whole row, which pushes
	-- whatever follows it out of the panel.
	local rowGap = ctx:px(6)
	local labelWidth = math.max(ctx:px(40), innerWidth - ctx:px(32) - rowGap)

	local rows = {}
	if top > 0 then rows[#rows + 1] = div():style(sty():w(innerWidth):h(top)) end
	for at = first, last do
		local file = state.files[at]
		rows[#rows + 1] = div()
			:style(sty():row():w(innerWidth):h(rowHeight):gap(rowGap):align("center"))
			:children(
				{
					ui.checkbox(
						ctx,
						{ checked = state.selected[file.filename] == true, onClick = { type = "soulseek:pick", filename = file.filename } }
					),
					div()
						:style(sty():column():w(labelWidth):gap(ctx:px(2)))
						:children(
							{
								text(files.baseName(file.filename))
									:style(ctx:s():w(labelWidth):text(ctx:type("sm")):weight("semibold"):fg(ctx:color("text")):ellipsis()),
								text(files.describe(file))
									:style(ctx:s():w(labelWidth):text(ctx:type("xs")):fg(ctx:color("muted")):ellipsis())
							}
						)
				}
			)
	end
	local bottom = fullHeight - top - (last - first + 1) * rowHeight
	if bottom > 0 then rows[#rows + 1] = div():style(sty():w(innerWidth):h(bottom)) end

	local listBox = div()
		:style(sty():column():w(innerWidth):h(listHeight)):scroll(offset):onScroll(assert(state.scrollHandler)):children(rows)

	local footerGap, cancelWidth, downloadWidth = ctx:px(8), ctx:px(80), ctx:px(120)
	local sizeWidth = math.max(ctx:px(40), innerWidth - cancelWidth - downloadWidth - footerGap * 2)
	local footer = div()
		:style(sty():row():w(innerWidth):h(footerHeight):gap(footerGap):align("center"))
		:children(
			{
				text("About " .. files.formatSize(bytes))
					:style(ctx:s():w(sizeWidth):text(ctx:type("sm")):fg(ctx:color("muted")):ellipsis()),
				ui.button(ctx, { label = "Cancel", width = cancelWidth, onClick = { type = "dismiss" } }),
				ui.button(
					ctx,
					{
						label = "Download",
						icon = "library",
						variant = "primary",
						width = downloadWidth,
						onClick = { type = "soulseek:startFolder" }
					}
				)
			}
		)

	local panelHeight = fixed + listHeight
	local panel = div()
		:style(
			sty()
				:w(panelWidth):h(panelHeight):column():pad(pad):gap(gap):radius(ctx:radius("lg")):bg(ctx:color("elevated"))
				:border(ctx:px(1), ctx:color("border")):shadow(0, ctx:px(16), ctx:px(42), "#00000080")
		):onClick({ type = "keep" }):children(
			filter ~= nil and { header, toolbar, filter, listBox, footer } or { header, toolbar, listBox, footer }
		)

	return div()
		:style(sty():fill():offset(0, 0):z(110):column():align("center"):justify("center"):bg(ctx:color("overlay")))
		:onClick({ type = "dismiss" }):children({ panel })
end

return folderDialog
