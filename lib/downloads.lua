-- Downloading the media in pasted rich text, in the background.

local micro = import("micro")
local shell = import("micro/shell")
local fmt = import("fmt")
local ioutil = import("io/ioutil")
local time = import("time")
local os = import("os")
local filepath = import("filepath")

local util = require("zettle.util")
local media = require("zettle.media")

-- ── Downloading remote media ────────────────────────────────────────────────
-- With zettle.download-media on, media in pasted rich text that live on the
-- web are downloaded beside the note. The paste happens at once, linking to
-- the remote URLs; each download runs in the background (as a curl process,
-- since plugin Lua can't start threads), and when it succeeds, the link's URL
-- is swapped for the local file. A failed download leaves the remote URL,
-- which still works, so failures need no cleanup.

local MAX_DOWNLOADS = 4 -- at once
local MAX_DOWNLOADS_PER_PASTE = 50

-- downloads[url] = { state = "pending", waiters = { { buf =, baseDir =, marker =, title = }, ... }, baseDir = ..., referer = ... }
--               or { state = "done", path = ..., baseDir = ... }
-- Failed downloads are forgotten, so pasting the URL again retries.
local downloads = {}

local queue = {} -- urls waiting for a free slot
local running = 0
local results = { done = 0, failed = 0 }

-- A file name for media downloaded from `url`: the URL's own name, with an
-- extension from its content type if it doesn't already have a media one.
local function downloadName(url, contentType)
	local path = url:match("^[%a][%w+.-]*://[^/]*(/[^?#]*)") or ""
	local name = util.urlDecode(path:match("([^/]*)$") or ""):gsub("[^%w%-%._]", "_")
	if name == "" or name:match("^[._]+$") then
		name = "media"
	end
	local mime = contentType:lower():match("^%s*([^;%s]+)") or ""
	local ext = media.extension(mime)
	local current = name:match("%.([^%.]+)$")
	if ext and not (current and media.EXTENSIONS[current:lower()]) then
		name = name .. "." .. ext
	end
	return name
end

-- Why a download failed, from what curl reported.
local function downloadFailure(status, exitCode, mime, message)
	if status == nil then
		return "curl didn't say what happened"
	elseif exitCode == "28" then
		return "timed out"
	elseif tonumber(status) >= 400 then
		return "HTTP " .. status
	elseif exitCode ~= "" and exitCode ~= "0" then
		return message ~= "" and util.printable(message) or ("curl error " .. exitCode)
	elseif status ~= "200" then
		return "HTTP " .. status
	elseif not (mime and media.extension(mime)) then
		return "got " .. util.printable(mime or "an unknown type") .. " instead of an image, video, audio or PDF"
	end
	return "not a valid file of its type (" .. util.printable(mime) .. ")"
end

-- A whole file, as a string, or nil.
local function readFile(path)
	local data, err = ioutil.ReadFile(path)
	if err ~= nil then
		return nil
	end
	return fmt.Sprintf("%s", data)
end

-- The file in `dir` with the same contents as `path`, among the names that
-- createUnique would have given it (see util.uniqueNames), or nil.
local function findIdentical(dir, name, path)
	local info, err = os.Stat(path)
	if err ~= nil then
		return nil
	end
	local contents
	for candidate in util.uniqueNames(dir, name) do
		local other, otherErr = os.Stat(candidate)
		if otherErr ~= nil then
			return nil
		end
		-- comparing sizes first means most files never need reading
		if not other:IsDir() and other:Size() == info:Size() then
			contents = contents or readFile(path)
			if contents ~= nil and readFile(candidate) == contents then
				return candidate
			end
		end
	end
	return nil
end

-- A marker for a pasted link, unique even among notes saved in other sessions.
-- It's the link's title until its download finishes, so that swapping the link
-- can't touch anything that the paste didn't insert.
local markerCount = 0
local function newMarker()
	markerCount = markerCount + 1
	return ("zettle:%x-%x"):format(time.Now():Unix(), markerCount)
end

-- The end of a Markdown link to `dest`.
local function linkEnd(dest, title)
	if title and title ~= "" then
		return "](" .. dest .. ' "' .. title:gsub('[\\"]', "\\%0") .. '")'
	end
	return "](" .. dest .. ")"
end

-- Point every copy of `waiter`'s marked link in its note at `dest`, restoring
-- the link's own title. Returns whether there were any.
local function swapLink(waiter, url, dest)
	local buf = waiter.buf
	if buf.Type.Readonly then
		return false
	end
	return util.replaceInBuffer(buf, linkEnd(url, waiter.marker), linkEnd(dest, waiter.title)) > 0
end

-- Give up on downloading `url`: put back its remote links, and forget it.
local function abandon(url)
	for _, waiter in ipairs(downloads[url].waiters) do
		if util.bufferIsOpen(waiter.buf) then
			swapLink(waiter, url, url)
		end
	end
	downloads[url] = nil
end

-- The file for a finished download beside a note in `baseDir`, copying it
-- there if need be, or nil if it's gone.
local function localCopy(entry, baseDir)
	local name = filepath.Base(entry.path)
	return findIdentical(baseDir, name, entry.path) or (util.copyUnique(entry.path, baseDir, name))
end

local startDownloads

-- The download of `url` failed, for `reason`: put back its links.
local function downloadFailed(url, reason)
	abandon(url)
	results.failed = results.failed + 1
	local message = ("zettle: couldn't download %s: %s"):format(util.printable(url:match("^[^?#]*")), reason)
	micro.Log(message)
	micro.InfoBar():Error(message)
end

-- `url` was downloaded to `file`: point its links at it.
local function downloadDone(url, file)
	local entry = downloads[url]
	entry.state, entry.path = "done", file
	local swapped = false
	for _, waiter in ipairs(entry.waiters) do
		if util.bufferIsOpen(waiter.buf) and util.bufferContains(waiter.buf, linkEnd(url, waiter.marker)) then
			-- a note in another folder needs its own copy
			local copy = waiter.baseDir == entry.baseDir and file or localCopy(entry, waiter.baseDir)
			if copy and swapLink(waiter, url, "./" .. util.urlEncode(filepath.Base(copy))) then
				swapped = true
			end
		end
	end
	entry.waiters = nil
	if swapped then
		results.done = results.done + 1
	else
		-- the link was edited away, or its note closed: keep the file, but
		-- a later paste should check that it's still there
		downloads[url] = nil
		micro.Log("zettle: downloaded " .. url .. " to " .. file .. " but its link is gone")
	end
end

-- After a download: start the next, and once they're all done, sum up.
local function downloadFinished()
	startDownloads()
	if running == 0 and #queue == 0 then
		-- a single failure's own error is more useful, so leave it showing
		if results.failed > 1 then
			micro
				.InfoBar()
				:Error(
					("zettle: downloaded %d files; %d failed and keep their URLs"):format(results.done, results.failed)
				)
		end
		results.done, results.failed = 0, 0
	end
end

-- Check what curl saved to `partPath` for `url`, as described in `report`
-- (see startDownload's -w), and save it beside the note. Returns the saved
-- file, or nil and why the download failed.
local function saveDownload(url, partPath, report)
	local status, exitCode, contentType, message = report:match("^(%d%d%d)\t(%d*)\t([^\t]*)\t(.*)$")
	local mime = contentType and contentType:lower():match("^%s*([^;%s]+)")
	if
		not (status == "200" and exitCode == "0" and mime and media.looksLike(mime, util.fileHead(partPath, 512) or ""))
	then
		micro.Log(("zettle: curl reported for %s: %s"):format(url, report))
		return nil, downloadFailure(status, exitCode, mime, message or "")
	end
	local baseDir = downloads[url].baseDir
	local name = downloadName(url, contentType)
	-- already beside the note, e.g. from pasting this page before
	local identical = findIdentical(baseDir, name, partPath)
	if identical then
		return identical
	end
	local f, dst = util.createUnique(baseDir, name)
	if f == nil then
		return nil, "couldn't save it: " .. util.printable(dst)
	end
	f:Close()
	local err = os.Rename(partPath, dst)
	if err ~= nil then
		os.Remove(dst)
		return nil, "couldn't save it: " .. util.printable(err:Error())
	end
	return dst
end

local function startDownload(url)
	local entry = downloads[url]
	local part, partPath = util.createUnique(entry.baseDir, ".zettle-download.part")
	if part == nil then
		downloadFailed(url, util.printable(partPath))
		downloadFinished()
		return
	end
	part:Close()
	running = running + 1
	local noop = function() end
	local args = {
		"-fsL",
		-- ";auto" alone sends no Referer except on redirects
		"-e",
		(entry.referer or "") .. ";auto",
		"--connect-timeout",
		"10",
		"--max-time",
		"60",
		"--max-filesize",
		"50M",
		"-o",
		partPath,
		"-w",
		"\n%{http_code}\t%{exitcode}\t%{content_type}\t%{errormsg}",
		url,
	}
	-- quoted for a POSIX shell, so the command can be copied from the log
	local quoted = {}
	for i, arg in ipairs(args) do
		quoted[i] = arg:find("^[%w%-%./:=_,@%%+]+$") and arg or ("'" .. arg:gsub("'", "'\\''") .. "'")
	end
	micro.Log("zettle: curl " .. table.concat(quoted, " "))
	shell.JobSpawn("curl", args, noop, noop, function(output)
		running = running - 1
		local file, reason = saveDownload(url, partPath, (output or ""):match("([^\n]*)\n?$"))
		-- (gone already if it was saved)
		os.Remove(partPath)
		if file then
			downloadDone(url, file)
		else
			downloadFailed(url, reason)
		end
		downloadFinished()
	end)
end

startDownloads = function()
	while running < MAX_DOWNLOADS and #queue > 0 do
		startDownload(table.remove(queue, 1))
	end
end

-- The Referer to send when downloading `url`: the page it was copied from,
-- if known, else the media's own site. Hotlink protection usually only
-- checks that the Referer is from the same site.
local function downloadReferer(url, pageUrl)
	if pageUrl then
		return pageUrl
	end
	local origin = url:match("^(https?://[^/?#]+)")
	return origin and origin .. "/" or nil
end

-- Start any queued downloads.
local function startQueuedDownloads()
	if #queue == 0 then
		return
	end
	if not util.installed("curl", "--version") then
		micro.InfoBar():Error("zettle: zettle.download-media needs curl, which isn't installed")
		for _, url in ipairs(queue) do
			abandon(url)
		end
		queue = {}
		return
	end
	startDownloads()
end

-- The local link for `url` if it's already been downloaded, copying the file
-- beside a note in `baseDir` if need be, or nil.
local function downloadedLink(url, baseDir)
	local entry = downloads[url]
	local file = entry and entry.state == "done" and localCopy(entry, baseDir)
	return file and "./" .. util.urlEncode(filepath.Base(file)) or nil
end

-- Download the media in `items`, { url =, marker =, title = }, whose marked
-- links have just been pasted into `buf`, to `baseDir`. Each link is swapped
-- for the local file when it's ready, or restored if the download fails.
local function queueDownloads(buf, baseDir, items, pageUrl)
	for _, item in ipairs(items) do
		local waiter = { buf = buf, baseDir = baseDir, marker = item.marker, title = item.title }
		local entry = downloads[item.url]
		if entry and entry.state == "pending" then
			-- already downloading: swap this paste's link too when it's done
			entry.waiters[#entry.waiters + 1] = waiter
		else
			downloads[item.url] = {
				state = "pending",
				waiters = { waiter },
				baseDir = baseDir,
				referer = downloadReferer(item.url, pageUrl),
			}
			queue[#queue + 1] = item.url
		end
	end
	startQueuedDownloads()
end

return {
	MAX_DOWNLOADS_PER_PASTE = MAX_DOWNLOADS_PER_PASTE,
	newMarker = newMarker,
	downloadedLink = downloadedLink,
	queueDownloads = queueDownloads,
}
