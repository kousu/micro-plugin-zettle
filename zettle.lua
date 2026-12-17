VERSION = "0.0.1"

local micro = import("micro")
local buffer = import("micro/buffer")
local config = import("micro/config")
local shell = import("micro/shell")
local time = import("time")
local os = import("os")
local runtime = import("runtime")
local filepath = import("filepath")
local strings = import("strings")

-- The vendored HTML-to-Markdown converter, markdownify (vendor/markdownify/),
-- which bundles the HTML parser lusoup. micro only loads a plugin's
-- top-level .lua files, so register their modules with package.preload, so
-- that require("markdownify") loads them from the plugin directory without
-- changing package.path.
local MARKDOWNIFY_DIR = filepath.Join(config.ConfigDir, "plug", "zettle", "vendor", "markdownify")
for _, module in ipairs({
	"markdownify",
	"markdownify.lusoup",
	"markdownify.lusoup.dom",
	"markdownify.lusoup.tokenizer",
	"markdownify.lusoup.treebuilder",
	"markdownify.lusoup.selector",
	"markdownify.lusoup.entities",
	"markdownify.lusoup.entity_table",
}) do
	if package.preload[module] == nil then
		local path = module:gsub("%.", "/")
		if module == "markdownify" or module == "markdownify.lusoup" then
			path = path .. "/init"
		end
		package.preload[module] = function()
			return assert(loadfile(filepath.Join(MARKDOWNIFY_DIR, path .. ".lua")))()
		end
	end
end

-- zettle's own modules, in lib/. micro runs every top-level .lua file as part
-- of the plugin, so they live in a subfolder, and are registered with
-- package.preload so that require() finds them without changing package.path.
local LIB_DIR = filepath.Join(config.ConfigDir, "plug", "zettle", "lib")
for _, name in ipairs({ "util", "media", "clipboard", "downloads", "base64", "paste" }) do
	local module = "zettle." .. name
	package.loaded[module] = nil -- so that `reload` picks up changes
	package.preload[module] = function()
		return assert(loadfile(filepath.Join(LIB_DIR, name .. ".lua")))()
	end
end

local util = require("zettle.util")
local paste = require("zettle.paste")

-- File extensions that should be opened inside micro rather than an external viewer.
local TEXT_EXTENSIONS = {
	txt = true,
	md = true,
	markdown = true,
	lua = true,
	py = true,
	js = true,
	ts = true,
	tsx = true,
	jsx = true,
	go = true,
	rs = true,
	c = true,
	h = true,
	cpp = true,
	cc = true,
	hpp = true,
	html = true,
	htm = true,
	css = true,
	json = true,
	yaml = true,
	yml = true,
	toml = true,
	sh = true,
	bash = true,
	zsh = true,
	fish = true,
	vim = true,
	el = true,
	rb = true,
	java = true,
	kt = true,
	swift = true,
	r = true,
	tex = true,
	xml = true,
	csv = true,
	ini = true,
	cfg = true,
	conf = true,
	sql = true,
	graphql = true,
	proto = true,
}

-- Returns true when the bufpane or buffer inside the pane is a markdown file.
local function isMarkdown(buf)
	if buf == nil then
		return false
	end
	if buf.Buf ~= nil then
		-- it was actually a BufPane
		buf = buf.Buf
	end
	local ft = buf.Settings["filetype"]
	return ft == "markdown"
end

-- Returns true when the path's extension suggests a text file.
local function isTextFile(path)
	local ext = path:match("%.([^%.]+)$")
	if ext then
		return TEXT_EXTENSIONS[ext:lower()] == true
	end
	return true -- no extension → assume text
end

-- Find the task checkbox in a "- [ ]" list item. Any single character in the
-- brackets counts: " " is unchecked, anything else (x, X, *, -, ✓ …) checked,
-- as Obsidian reads it. Returns the 1-based byte position of the "[" (also its
-- 0-based column, as only ASCII precedes it) and the character, or nil.
local function findCheckbox(line)
	return line:match("^%s*-%s+()%[([^%]][\128-\191]*)%]")
end

-- Whether 0-based byte column `x` of `line` is on its checkbox's [ ] / [x].
local function onCheckbox(line, x)
	local pos, mark = findCheckbox(line)
	return pos ~= nil and x >= pos - 1 and x <= pos + #mark
end

-- Toggle the checkbox on `line` (0-based row `y` in `bp`): unchecked becomes
-- "[x]", any checked mark becomes "[ ]". Returns true if a change was made.
local function toggleTodoOnLine(bp, y)
	if bp.Buf.Type.Readonly then
		return false
	end
	local pos, mark = findCheckbox(bp.Buf:Line(y))
	if not pos then
		return false
	end
	local savedX, savedY = bp.Cursor.X, bp.Cursor.Y
	-- The box spans 0-based columns (pos-1)..(pos+1); Replace's end is exclusive.
	bp.Buf:Replace(buffer.Loc(pos - 1, y), buffer.Loc(pos + 2, y), mark == " " and "[x]" or "[ ]")
	bp.Cursor:GotoLoc(buffer.Loc(savedX, savedY))
	return true
end

-- The 0-based byte offset in `line` of character column `x`, as
-- bp.Cursor.X counts: the cursor counts characters, Lua strings count bytes.
local function byteCol(line, x)
	local n = 0
	for i = 1, #line do
		local b = line:byte(i)
		if b < 128 or b >= 192 then
			if n == x then
				return i - 1
			end
			n = n + 1
		end
	end
	return #line
end

-- Parse the inside of a markdown link's parentheses, starting at `pos` in
-- `line`, just after the '(': a destination, either <...> or without spaces
-- (with balanced parentheses), then an optional title in "...", '...' or
-- (...). Returns the destination and the position of the closing ')', or nil.
local function parseLinkTail(line, pos)
	pos = line:find("%S", pos) or #line + 1
	local dest
	if line:sub(pos, pos) == "<" then
		local close = line:find(">", pos + 1, true)
		if not close then
			return nil
		end
		dest, pos = line:sub(pos + 1, close - 1), close + 1
	else
		local start, depth = pos, 0
		while pos <= #line do
			local c = line:sub(pos, pos)
			if c == "\\" then
				pos = pos + 1
			elseif c == "(" then
				depth = depth + 1
			elseif c == ")" then
				if depth == 0 then
					break
				end
				depth = depth - 1
			elseif c:match("%s") then
				break
			end
			pos = pos + 1
		end
		dest = line:sub(start, pos - 1)
	end
	pos = line:find("%S", pos) or #line + 1
	local open = line:sub(pos, pos)
	local close = ({ ['"'] = '"', ["'"] = "'", ["("] = ")" })[open]
	if close then
		-- a title, which can hold escaped closing quotes
		pos = pos + 1
		while pos <= #line and line:sub(pos, pos) ~= close do
			pos = pos + (line:sub(pos, pos) == "\\" and 2 or 1)
		end
		pos = line:find("%S", pos + 1) or #line + 1
	end
	if line:sub(pos, pos) ~= ")" then
		return nil
	end
	return dest, pos
end

-- If `curX` (0-based byte column) sits inside a markdown link [text](path) or
-- [text](path "title"), return the path string. Otherwise return nil.
local function linkPathAtCol(line, curX)
	local pos = 1
	while pos <= #line do
		local s, e = line:find("%[.-%]", pos)
		if not s then
			break
		end

		-- The link syntax requires '(' immediately after ']'
		local dest, closePos
		if line:sub(e + 1, e + 1) == "(" then
			dest, closePos = parseLinkTail(line, e + 2)
		end
		if closePos then
			-- Full link span: columns (s-1)..(closePos-1) inclusive (0-based)
			if curX >= s - 1 and curX <= closePos - 1 then
				return dest
			end
			pos = closePos + 1
		else
			pos = e + 1
		end
	end
	return nil
end

-- Navigation back-stack: each entry is an absolute file path with optional #fragment.
local backStack = {}

-- Root of the wiki: wherever the nearest .zettle file is
-- (some features still work without finding this)
local zettleRoot = nil

local function findVaultRoot()
	local cwd, err = os.Getwd()
	if err ~= nil then
		micro.InfoBar():Error("Finding zettle root: " .. tostring(err))
		return
	end

	-- Walk up the directory tree
	local dir = cwd
	while true do
		local candidate = filepath.Join(dir, ".zettle")
		micro:Log("Checking for .zettle in " .. candidate)
		local _, serr = os.Stat(candidate)
		if serr == nil then
			return dir
		end
		local parent = filepath.Dir(dir)
		if parent == dir then
			return
		end
		dir = parent
	end
end

-- Jump bp's cursor to the first header whose anchor matches `fragment`.
local function jumpToFragment(bp, fragment)
	if not fragment or fragment == "" then
		return
	end
	for y = 0, bp.Buf:LinesNum() - 1 do
		local line = bp.Buf:Line(y)
		if line:match("^#+%s") and util.slugify(line) == fragment then
			bp.Cursor:GotoLoc(buffer.Loc(0, y))
			bp:Center()
			return
		end
	end
	micro.InfoBar():Message("Section not found: #" .. fragment)
end

-- Return the anchor slug of the nearest markdown header at or above the cursor, or nil.
local function nearestFragment(bp)
	for y = bp.Cursor.Y, 0, -1 do
		local line = bp.Buf:Line(y)
		if line:match("^#+%s") then
			return util.slugify(line)
		end
	end
	return nil
end

-- Push the current position onto the back-stack before any navigation.
function PushBack(bp)
	if bp.Buf.AbsPath == "" then
		return
	end
	backStack[#backStack + 1] = {
		path = bp.Buf.AbsPath,
		fragment = nearestFragment(bp),
		x = bp.Cursor.X,
		y = bp.Cursor.Y,
	}
end

-- Open `path` (possibly relative to the current buffer) in micro or an external viewer.
local function openPath(bp, uri)
	-- Open a URI or file path with the OS default handler (non-blocking).
	local function openWithSystem(uri)
		local time = import("time")
		micro.InfoBar():Message("Opening: " .. uri)
		local cmd = runtime.GOOS == "darwin" and "open" or "xdg-open"
		local noop = function() end
		shell.JobSpawn(cmd, { uri }, noop, noop, noop)
		micro.After(3 * time.Second, function()
			micro.InfoBar():Reset()
		end)
	end

	-- Anything containing a scheme ("word://..." or "mailto:...") goes to the
	-- system viewer rather than being treated as an internal file path.
	-- (this *includes* file:// links -- those will open with the system viewer)
	if uri:match("^[%a][%a%d+%-%.]*://") or uri:match("^mailto:") then
		openWithSystem(uri)
		return
	end

	-- Anything else we assume is a file path
	local path = util.urlDecode(uri)

	-- Split off a #fragment before any other processing.
	local fragment
	local hashPos = path:find("#", 1, true)
	if hashPos then
		fragment = path:sub(hashPos + 1)
		path = path:sub(1, hashPos - 1)
	end

	if path == "" then
		-- A bare #fragment with no file path means jump within the current buffer.
		path = bp.Buf.AbsPath
	else
		-- resolve path relative to the open buffer
		-- micro:Log("bp.Buf.AbsPath = " .. bp.Buf.AbsPath)
		-- micro:Log("path = " .. path)
		-- micro:Log("filepath.Dir(bp.Buf.AbsPath) = " .. filepath.Dir(bp.Buf.AbsPath))
		path = filepath.Join(filepath.Dir(bp.Buf.AbsPath), path)
		-- micro:Log("edited path = " .. path)
	end

	-- Verify the file exists.
	-- XXX should we only allow opening files *within the vault*? is it a security problem otherwise?
	local _, err = os.Stat(path)
	if err ~= nil then
		micro.InfoBar():Error("File not found: " .. path)
		return
	end

	if isTextFile(path) then
		-- follow wiki links
		PushBack(bp)
		if path ~= bp.Buf.AbsPath then
			bp:HandleCommand("open " .. path)
		end
		if fragment and fragment ~= "" then
			jumpToFragment(bp, fragment)
		end
	else
		-- open
		-- TODO: can this be refactored to be combined with the URI case?
		openWithSystem(path)
	end
end

-- Toggle blockquote prefix on all selected lines.
-- Inserts "> " after each line's leading whitespace, or removes it if every
-- selected line already has it.
local function toggleBlockquoteLines(bp)
	local cur = bp.Cursor
	if not cur:HasSelection() then
		return false
	end

	-- CurSelection is a 2-element Go array; luar exposes it 1-indexed.
	-- sel[1] = CurSelection[0] (SetSelectionStart), sel[2] = CurSelection[1] (SetSelectionEnd).
	local sel = cur.CurSelection
	local startY = sel[1].Y
	local endY = sel[2].Y
	local endX = sel[2].X
	-- Track which sel index is the "bottom" of the selection so we can
	-- extend it later if needed.
	local bottomIsFirst = false
	-- Normalize direction
	if startY > endY or (startY == endY and sel[1].X > sel[2].X) then
		startY, endY = endY, startY
		endX = sel[1].X
		bottomIsFirst = true
	end
	-- If selection ends at col 0 of a line, don't include that line
	if endX == 0 and endY > startY then
		endY = endY - 1
	end

	-- Determine whether every line is already quoted at its indent level.
	local allQuoted = true
	for y = startY, endY do
		local line = bp.Buf:Line(y)
		local indent = line:match("^(%s*)") or ""
		local rest = line:sub(#indent + 1)
		if not rest:match("^> ") then
			allQuoted = false
			break
		end
	end

	if allQuoted then
		-- Extend the bottom of the selection one character into the next line
		-- before removing "> " prefixes. Without this, the deletions on the
		-- last line pull the selection endpoint back, so a subsequent toggle
		-- would miss that line.
		local extended = buffer.Loc(1, endY)
		if bottomIsFirst then
			cur:SetSelectionStart(extended)
		else
			cur:SetSelectionEnd(extended)
		end
	end

	-- Apply the toggle. Iterate bottom-up so column positions on earlier
	-- lines aren't affected by changes to later ones (though here only
	-- intra-line edits happen, top-down would also be fine).
	for y = endY, startY, -1 do
		local line = bp.Buf:Line(y)
		local indent = line:match("^(%s*)") or ""
		local col = #indent -- 0-based insert/delete column
		if allQuoted then
			-- Remove the "> " (2 chars) that follows the indent.
			bp.Buf:Replace(buffer.Loc(col, y), buffer.Loc(col + 2, y), "")
		else
			bp.Buf.EventHandler:Insert(buffer.Loc(col, y), "> ")
		end
	end

	return true
end

function prePaste(bp)
	if not isMarkdown(bp) then
		return true
	end
	return paste.pasteClipboard(bp)
end

-- ── Exported actions ─────────────────────────────────────────────────────────

-- RunInteractiveShell takes one string and splits it into arguments
-- (no shell is involved), so quote the path for that splitter.
local function quoteArg(s)
	return "'" .. s:gsub("'", "'\\''") .. "'"
end

function PreviewMarkdown(bp)
	if not isMarkdown(bp) then
		micro.InfoBar():Error("zettle: not a markdown file")
		return false
	end

	micro:Log("previewing with glow: " .. bp.Buf.AbsPath)
	shell.RunInteractiveShell("glow -p " .. quoteArg(bp.Buf.AbsPath), true, false)
end

-- ToggleTodo toggles the TODO checkbox only when the cursor is within the [ ] / [x] (or any other mark) characters.
function ToggleTodo(bp)
	if not isMarkdown(bp) then
		return false
	end
	local line = bp.Buf:Line(bp.Cursor.Y)
	if not onCheckbox(line, byteCol(line, bp.Cursor.X)) then
		return false
	end
	return toggleTodoOnLine(bp, bp.Cursor.Y)
end

-- OpenLink follows the markdown link under the cursor, if any.
function OpenLink(bp)
	if not isMarkdown(bp) then
		return false
	end
	if bp.Cursor.X == 0 then
		-- if a link is the first thing on a line
		-- it would be impossible to move it down
		-- there's a workaround: type anything _besides_ enter, like a space or a "- ",
		-- and then move that line down.
		return false
	end
	local line = bp.Buf:Line(bp.Cursor.Y)
	local path = linkPathAtCol(line, byteCol(line, bp.Cursor.X))
	if path then
		openPath(bp, path)
		return true
	end
	return false
end

-- ToggleBlockquote wraps/unwraps the selected lines as a blockquote.
-- When there is no selection (or not in a markdown buffer), falls back to
-- inserting a literal ">" character.
function ToggleBlockquote(bp)
	if bp.Buf.Type.Readonly then
		return false
	end
	if isMarkdown(bp) and bp.Cursor:HasSelection() then
		return toggleBlockquoteLines(bp)
	end
	-- Fallback: insert the character normally.
	bp.Buf.EventHandler:Insert(buffer.Loc(bp.Cursor.X, bp.Cursor.Y), ">")
	bp.Cursor:GotoLoc(buffer.Loc(bp.Cursor.X + 1, bp.Cursor.Y))
	return true
end

-- Width in columns of a run of leading whitespace, expanding tabs.
local function indentWidth(ws, tabsize)
	local w = 0
	for c in ws:gmatch(".") do
		w = c == "\t" and (math.floor(w / tabsize) + 1) * tabsize or w + 1
	end
	return w
end

-- Parse line `y` of `buf`: its leading whitespace and width, and, when it is a
-- list item, the column where the item's text starts.
local function parseIndent(buf, y, tabsize)
	local line = buf:Line(y)
	local ws = line:match("^%s*")
	local w = indentWidth(ws, tabsize)
	local marker, space = line:sub(#ws + 1):match("^([-*+])( +)")
	if not marker then
		marker, space = line:sub(#ws + 1):match("^(%d+[.)])( +)")
	end
	return {
		ws = ws,
		width = w,
		blank = #ws == #line,
		content = marker and w + #marker + #space or nil,
	}
end

-- Number of characters (not bytes) in a UTF-8 string, as buffer.Loc counts.
local function utf8len(s)
	return select(2, s:gsub("[^\128-\191]", ""))
end

-- ContinueList starts a new list item when Enter is pressed in a Markdown
-- list item: same indentation (and blockquote prefix), same bullet, the next
-- number for ordered lists, and an unchecked box for task items. Pressing
-- Enter on an empty item removes its marker instead, ending the list.
-- Split a list item's line into its prefix parts, or nil if it isn't one.
local function listItem(line)
	local indent, marker, space = line:match("^([%s>]*)([-*+])(%s+)")
	local num, delim
	if not indent then
		indent, num, delim, space = line:match("^([%s>]*)(%d+)([.)])(%s+)")
		if not indent then
			return nil
		end
		marker = num .. delim
	end
	local prefix = indent .. marker .. space
	local box = line:sub(#prefix + 1):match("^%[[^%]][\128-\191]*%]%s+")
	return {
		indent = indent, marker = marker, space = space, num = num, delim = delim,
		box = box, full = prefix .. (box or ""),
	}
end

-- The prefix for the item after `item`: the next number, an unchecked box.
local function nextPrefix(item)
	local marker = item.num and (tostring(tonumber(item.num) + 1) .. item.delim) or item.marker
	return item.indent .. marker .. item.space .. (item.box and "[ ] " or "")
end

-- The list item that the continuation line `y` (indented `w` columns) belongs
-- to: the nearest item above whose text starts at or before column `w`.
local function owningItem(buf, y, w, tabsize)
	for i = y - 1, 0, -1 do
		local l = parseIndent(buf, i, tabsize)
		if not l.blank then
			if l.content and l.width < w and l.content <= w then
				return listItem(buf:Line(i))
			end
			if l.width < w then
				return nil
			end
		end
	end
	return nil
end

-- The last line of the list item subtree starting at line `y`: following
-- lines indented deeper than it, not counting trailing blank lines. Returns
-- `y` when the item has no children.
local function subtreeEnd(buf, y, tabsize)
	local item = parseIndent(buf, y, tabsize)
	local last = y
	for i = y + 1, buf:LinesNum() - 1 do
		local l = parseIndent(buf, i, tabsize)
		if not l.blank then
			if l.width <= item.width then
				break
			end
			last = i
		end
	end
	return last
end

function ContinueList(bp)
	if not isMarkdown(bp) or bp.Buf.Type.Readonly or bp.Cursor:HasSelection() then
		return false
	end
	local buf = bp.Buf
	local y = bp.Cursor.Y
	local line = buf:Line(y)
	local item = listItem(line)

	if not item then
		-- A blank continuation line of a multi-line item (Enter pressed twice
		-- in the item): turn it into the next item.
		local tabsize = math.max(1, buf.Settings["tabsize"])
		local l = parseIndent(buf, y, tabsize)
		if not l.blank or l.width == 0 then
			return false
		end
		local owner = owningItem(buf, y, l.width, tabsize)
		if not owner then
			return false
		end
		local new = nextPrefix(owner)
		buf:Replace(buffer.Loc(0, y), buffer.Loc(utf8len(line), y), new)
		bp.Cursor:GotoLoc(buffer.Loc(utf8len(new), y))
		return true
	end

	-- Only when the cursor is past the marker; otherwise a plain newline.
	if bp.Cursor.X < utf8len(item.full) then
		return false
	end

	-- Empty item: drop the marker, keeping the indentation, to end the list.
	if line:sub(#item.full + 1):match("^%s*$") then
		buf:Replace(buffer.Loc(0, y), buffer.Loc(utf8len(line), y), item.indent)
		bp.Cursor:GotoLoc(buffer.Loc(utf8len(item.indent), y))
		return true
	end

	-- At the end of an item that has nested children, a new item goes after
	-- the whole subtree, as a sibling: the existing item is left alone.
	local tabsize = math.max(1, buf.Settings["tabsize"])
	local last = subtreeEnd(buf, y, tabsize)
	if last > y and bp.Cursor.X == utf8len(line) then
		local new = nextPrefix(item)
		buf:Insert(buffer.Loc(utf8len(buf:Line(last)), last), "\n" .. new)
		bp.Cursor:GotoLoc(buffer.Loc(utf8len(new), last + 1))
		return true
	end

	local new = nextPrefix(item)
	buf:Insert(buffer.Loc(bp.Cursor.X, y), "\n" .. new)
	bp.Cursor:GotoLoc(buffer.Loc(utf8len(new), y + 1))
	return true
end

-- ── List nesting ─────────────────────────────────────────────────────────────

-- Shift the list item at the cursor, with its continuation lines and nested
-- items, so its marker sits at column `target(item, rows)`, which returns nil
-- to leave it alone. Returns false when the cursor is not on a list item.
local function shiftListItem(bp, target)
	if not isMarkdown(bp) or bp.Buf.Type.Readonly or bp.Cursor:HasSelection() then
		return false
	end
	local buf = bp.Buf
	local tabsize = math.max(1, buf.Settings["tabsize"])
	local y = bp.Cursor.Y
	local item = parseIndent(buf, y, tabsize)
	if not item.content then
		return false
	end
	local to = target(item, y, tabsize)
	if to == nil or to == item.width then
		return true
	end

	-- The item's subtree: following lines indented deeper, and blank lines
	-- between them (but not trailing ones).
	local last = y
	for i = y + 1, buf:LinesNum() - 1 do
		local l = parseIndent(buf, i, tabsize)
		if not l.blank then
			if l.width <= item.width then
				break
			end
			last = i
		end
	end

	local delta = to - item.width
	-- Always spaces: list nesting lines up with text columns (3 under "1. "),
	-- which tabs can't express.
	local function render(w)
		return string.rep(" ", w)
	end
	local cx = bp.Cursor.X
	for i = y, last do
		local l = parseIndent(buf, i, tabsize)
		if not l.blank then
			local new = render(math.max(0, l.width + delta))
			buf:Replace(buffer.Loc(0, i), buffer.Loc(#l.ws, i), new)
			if i == y then
				cx = math.max(#new, cx - #l.ws + #new)
			end
		end
	end
	bp.Cursor:GotoLoc(buffer.Loc(cx, y))
	return true
end

-- IndentListItem nests the list item at the cursor under the item before it,
-- lining its marker up with that item's text (2 columns under "- ", 3 under
-- "1. "). Without an earlier item at the same level it does nothing.
function IndentListItem(bp)
	return shiftListItem(bp, function(item, y, tabsize)
		for i = y - 1, 0, -1 do
			local l = parseIndent(bp.Buf, i, tabsize)
			if not l.blank and l.width <= item.width then
				if l.width == item.width and l.content then
					return l.content
				end
				return nil
			end
		end
		return nil
	end)
end

-- OutdentListItem moves the list item at the cursor out to its parent's
-- marker column, or to the margin when there is no parent.
function OutdentListItem(bp)
	return shiftListItem(bp, function(item, y, tabsize)
		if item.width == 0 then
			return nil
		end
		for i = y - 1, 0, -1 do
			local l = parseIndent(bp.Buf, i, tabsize)
			if not l.blank and l.width < item.width then
				if l.content then
					return l.width
				end
				break
			end
		end
		return 0
	end)
end

-- Activate tries ToggleTodo first, then OpenLink.
-- Bound to Ctrl-Space so one key handles both gestures.
function Activate(bp)
	if ToggleTodo(bp) then
		return true
	end
	return OpenLink(bp)
end

local function syncBufPane(bp)
	if bp.Buf.Type.Scratch then
		return
	end
	local absPath = bp.Buf.AbsPath
	if absPath == nil or absPath == "" then
		return
	end

	if bp:Tab() ~= micro.CurTab() then
		-- only do the expensive filemanager redraw if we're the visible pane
		-- micro:Log("zettle is skipping update because this pane is off-screen")
		return
	end

	require("filemanager").Focus(absPath)
	if zettleRoot ~= nil then
		bp.Buf.Path = filepath.Rel(zettleRoot, absPath)
	end
end

function onBufPaneOpen(bp)
	syncBufPane(bp)
end

function onSetActive(bp)
	-- micro:Log("onSetActive")
	-- this runs when a pane is *switched* including when the filemanager is opened/closed
	syncBufPane(bp)
end

-- onMousePress is called after micro has already moved the cursor to the
-- clicked position, so bp.Cursor.{X,Y} reflect the click location.
function onMousePress(bp, me)
	if not isMarkdown(bp) then
		return false
	end

	local y = bp.Cursor.Y
	local line = bp.Buf:Line(bp.Cursor.Y)
	local curX = byteCol(line, bp.Cursor.X)

	-- 1. If the click landed on the [ ] / [x] (or any other mark) characters, toggle the checkbox.
	if onCheckbox(line, curX) then
		toggleTodoOnLine(bp, y)
		return false
	end

	-- 2. If the click landed on a [text](path) link, open the target.
	local path = linkPathAtCol(line, curX)
	if path then
		openPath(bp, path)
	end

	return false
end

-- NavigateBack pops the back-stack and restores the previous file and cursor position.
function NavigateBack(bp)
	if #backStack == 0 then
		micro.InfoBar():Message("zettle: nothing to go back to")
		return false
	end
	local prev = backStack[#backStack]
	backStack[#backStack] = nil
	if prev.path ~= bp.Buf.AbsPath then
		bp:HandleCommand("open " .. prev.path)
	end
	local inBounds = prev.y < bp.Buf:LinesNum() and prev.x <= #bp.Buf:Line(prev.y)
	if inBounds then
		bp.Cursor:GotoLoc(buffer.Loc(prev.x, prev.y))
		bp:Center()
	else
		jumpToFragment(bp, prev.fragment)
	end
	return true
end

-- ── Initialisation ────────────────────────────────────────────────────────────

-- preinit runs before any plugin's init(), so we pre-populate GlobalSettings with
-- filemanager.openonstart=false before filemanager's init() registers it.
-- RegisterCommonOption only writes the default when the key is absent, so our value wins.
-- SetGlobalOptionNative is used because the option isn't registered yet at this point.
function preinit()
	-- Default to keeping the file tree closed, but respect an explicit user setting
	-- in settings.json (which is loaded into GlobalSettings before preinit runs).
	if config.GetGlobalOption("filemanager.openonstart") == nil then
		config.SetGlobalOptionNative("filemanager.openonstart", false)
	end
end

function init()
	-- convert rich text to Markdown when pasting it with Ctrl-V
	config.RegisterCommonOption("zettle", "convert-html", true)
	-- download the media in pasted rich text beside the note
	config.RegisterCommonOption("zettle", "download-media", false)

	zettleRoot = findVaultRoot()
	if zettleRoot ~= nil then
		micro.Log("zettle vault: " .. zettleRoot)
		micro.InfoBar():Message("zettle vault: " .. zettleRoot)
		micro.After(5 * time.Second, function()
			micro.InfoBar():Reset()
		end)

		os.Chdir(zettleRoot)
		require("filemanager").update_current_dir(zettleRoot)

		-- Enable autosaving.
		-- Setting this deadlocks if called too early but a delay to let micro
		-- boot, avoids it. (XXX perhaps a bug to report?)
		micro.After(1 * time.Second, function()
			config.SetGlobalOption("autosave", "15")
		end)
	end

	-- Default keybinds; users can override in their bindings.json.
	-- Markdown features
	config.TryBindKey("Enter", "lua:zettle.Activate|lua:zettle.ContinueList|InsertNewline", false)
	config.TryBindKey("Tab", "lua:zettle.IndentListItem|Autocomplete|IndentSelection|InsertTab", false)
	config.TryBindKey("Backtab", "CycleAutocompleteBack|lua:zettle.OutdentListItem|OutdentSelection|OutdentLine", false)
	config.TryBindKey(">", "lua:zettle.ToggleBlockquote", false)
	config.TryBindKey("Ctrl-P", "lua:zettle.PreviewMarkdown", false)
	-- Wiki features
	config.TryBindKey("Alt-Left", "lua:zettle.NavigateBack|StartOfTextToggle", false)
end
