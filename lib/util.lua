-- Small helpers shared by zettle's modules.

local micro = import("micro")
local buffer = import("micro/buffer")
local shell = import("micro/shell")
local filepath = import("filepath")
local io = import("io")
local os = import("os")

-- Decode %XX percent-encoding in a URL path component.
local function urlDecode(s)
	return (s:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end))
end

-- Percent-encode a file path for use in a markdown link.
-- Encodes everything except unreserved characters and '/'.
local function urlEncode(s)
	return (s:gsub("([^%w%-%.%_%~%/])", function(c)
		return string.format("%%%02X", string.byte(c))
	end))
end

-- `s` made safe to show in the InfoBar, when it comes from outside: no
-- control characters, and not too long.
local function printable(s)
	s = s:gsub("%c", "?")
	return #s > 80 and (s:sub(1, 77) .. "...") or s
end

-- Is `cmd` installed? Runs it with `versionFlag` (we can't search PATH from Lua).
local function installed(cmd, versionFlag)
	local _, err = shell.ExecCommand(cmd, versionFlag)
	return err == nil
end

-- The first `n` bytes of the file at `path`, as a string, or nil and an
-- error string. (Reading it in Lua would mean reading all of it.)
local function fileHead(path, n)
	local head, err = shell.ExecCommand("head", "-c", tostring(n), path)
	if err ~= nil then
		return nil, err:Error()
	end
	return head
end

-- Convert a markdown header line to its GitHub-style anchor slug.
-- e.g. "## Guide to Your New Life!" → "guide-to-your-new-life"
local function slugify(line)
	-- Strip leading #'s and surrounding whitespace
	local text = line:match("^#+%s+(.-)%s*$") or line
	text = text:lower()
	-- Remove anything that isn't alphanumeric, space, or hyphen
	text = text:gsub("[^%w%s%-]", "")
	-- Collapse spaces/runs to a single hyphen
	text = text:gsub("%s+", "-")
	return text
end

-- Copy the contents of file `src` into the open file `dstFile`.
-- Returns an error string, or nil on success.
local function copyInto(src, dstFile)
	local srcFile, err = os.Open(src)
	if err ~= nil then
		return err:Error()
	end
	local _, err2 = io.Copy(dstFile, srcFile)
	srcFile:Close()
	if err2 ~= nil then
		return err2:Error()
	end
	return nil
end

-- The paths in `dir` that a file named `name` can be given, in order:
-- `name` itself, then with "-1", "-2", ... before the extension.
local function uniqueNames(dir, name)
	local stem, ext = name:match("^(.+)(%.[^%.]+)$")
	if not stem then
		stem, ext = name, ""
	end
	local n = -1
	return function()
		n = n + 1
		if n >= 500 then
			return nil
		end
		return filepath.Join(dir, n == 0 and name or (stem .. "-" .. n .. ext))
	end
end

-- Create a new file in `dir` named `name`, or the first of uniqueNames that
-- isn't taken. Never overwrites an existing file.
-- Returns the open file and its path, or nil and an error string.
local function createUnique(dir, name)
	local flags = os.O_WRONLY + os.O_CREATE + os.O_EXCL
	for path in uniqueNames(dir, name) do
		local f, err = os.OpenFile(path, flags, tonumber("644", 8))
		if err == nil then
			return f, path
		elseif not os.IsExist(err) then
			return nil, err:Error()
		end
	end
	return nil, "too many files named like " .. name
end

-- Copy the file `src` into a new file in `dir`, named as createUnique names it.
-- Returns the new file's path, or nil and an error string.
local function copyUnique(src, dir, name)
	local f, dst = createUnique(dir, name)
	if f == nil then
		return nil, dst
	end
	local err = copyInto(src, f)
	f:Close()
	if err ~= nil then
		os.Remove(dst)
		return nil, err
	end
	return dst
end

-- Is this buffer still open in some pane?
local function bufferIsOpen(buf)
	local ok, open = pcall(function()
		local tabs = micro.Tabs().List
		for i = 1, #tabs do
			local panes = tabs[i].Panes
			for j = 1, #panes do
				local pane = panes[j]
				if pane.Buf == buf then
					return true
				end
			end
		end
		return false
	end)
	-- if the panes can't be inspected, assume it's open
	return not ok or open
end

-- The number of characters in `s`.
local function runeCount(s)
	return select(2, s:gsub("[^\128-\191]", ""))
end

-- Does `buf` contain the one-line `needle`?
local function bufferContains(buf, needle)
	for y = 0, buf:LinesNum() - 1 do
		if buf:Line(y):find(needle, 1, true) then
			return true
		end
	end
	return false
end

-- Replace every occurrence of the one-line `needle` in `buf` with the
-- one-line `replacement`. Returns how many there were.
local function replaceInBuffer(buf, needle, replacement)
	local count = 0
	for y = 0, buf:LinesNum() - 1 do
		local line = buf:Line(y)
		local starts = {}
		local s, e = line:find(needle, 1, true)
		while s do
			starts[#starts + 1] = s
			s, e = line:find(needle, e + 1, true)
		end
		-- from the last, so that each replacement leaves the others' columns alone
		for i = #starts, 1, -1 do
			local from = buffer.Loc(runeCount(line:sub(1, starts[i] - 1)), y)
			local to = buffer.Loc(runeCount(line:sub(1, starts[i] + #needle - 1)), y)
			buf.EventHandler:Replace(from, to, replacement)
		end
		count = count + #starts
	end
	return count
end

return {
	urlDecode = urlDecode,
	urlEncode = urlEncode,
	printable = printable,
	installed = installed,
	fileHead = fileHead,
	slugify = slugify,
	uniqueNames = uniqueNames,
	createUnique = createUnique,
	copyUnique = copyUnique,
	bufferIsOpen = bufferIsOpen,
	bufferContains = bufferContains,
	replaceInBuffer = replaceInBuffer,
}
