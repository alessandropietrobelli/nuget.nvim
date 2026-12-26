-- Quick answers from the feeds while `dotnet list package` takes its time.
--
-- On a large solution `--outdated` and `--deprecated` take minutes: they ask every feed about
-- every package of every project. Asking each package's own feed (feeds.lua) takes seconds: the
-- flat container lists a package's versions, nuget.org's vulnerability index is what NuGet audit
-- itself uses, and a version's metadata says whether it is deprecated. The dotnet reports that
-- are on (`verify`) still run and override these answers when they arrive; they are the only
-- source for a package whose feed cannot be told or does not let us in.
local semver = require("nuget.semver")

local M = {}

M.flat_container = "https://api.nuget.org/v3-flatcontainer/"
M.vulnerability_index = "https://api.nuget.org/v3/vulnerabilities/index.json"

local SEVERITY = { [0] = "Low", [1] = "Moderate", [2] = "High", [3] = "Critical" }

local ESCAPES = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

--- A value between the quotes of a curl config file.
---@param s string
---@return string
local function quoted(s)
  return (s:gsub('[\\"\n\r\t]', ESCAPES))
end

--- GET a document. On failure `err` says why: "missing" when the server answered 404 (the package
--- or version is not there), "denied" when it wants other credentials (401, 403, or the 203 of a
--- sign-in page), "failed" for anything else (no curl, no network, a server error), which is worth
--- asking again later.
---
--- The URL and the credentials go through curl's standard input: the arguments of a process are
--- visible to every other one, and some feeds have a key in their URL.
---@param url string
---@param cb fun(body: string?, err: "missing"|"denied"|"failed"|nil)
---@param auth string? "user:password" for this host; curl does not pass it on to another one
function M.get(url, cb, auth)
  local cmd = { "curl", "-sL", "--compressed", "--max-time", "20", "-w", "\n%{http_code}", "--config", "-" }
  local stdin = ('url = "%s"\n'):format(quoted(url))
  if auth then
    stdin = stdin .. ('user = "%s"\n'):format(quoted(auth))
  end
  local spawned = pcall(vim.system, cmd, { text = true, stdin = stdin }, function(result)
    vim.schedule(function()
      local body, status = (result.stdout or ""):match("^(.*)\n(%d%d%d)$")
      if result.code ~= 0 or not status then
        return cb(nil, "failed")
      elseif status == "404" then
        return cb(nil, "missing")
      elseif status == "401" or status == "403" or status == "203" then
        return cb(nil, "denied")
      elseif not status:match("^2") then
        return cb(nil, "failed")
      end
      cb(body)
    end)
  end)
  -- vim.system raises when curl is not installed
  if not spawned then
    vim.schedule(function()
      cb(nil, "failed")
    end)
  end
end

--- GET a JSON document, failing as `get` does; a body that is not JSON is "failed" too.
---@param url string
---@param cb fun(data: table?, err: "missing"|"denied"|"failed"|nil)
local function get_json(url, cb)
  M.get(url, function(body, err)
    if not body then
      return cb(nil, err)
    end
    local ok, data = pcall(vim.json.decode, body, { luanil = { object = true, array = true } })
    if ok and type(data) == "table" then
      cb(data)
    else
      cb(nil, "failed")
    end
  end)
end
M.get_json = get_json

--- Why the quick checks cannot run, or nil when they can: they must be on, curl must be there,
--- and nuget.org, which has the vulnerability database, must not be left out of `sources`.
---@param config NugetConfig
---@return string?
function M.why_disabled(config)
  if not config.fast then
    return "`fast` is off"
  elseif vim.fn.executable("curl") ~= 1 then
    return "curl is not installed"
  elseif config.sources then
    for _, s in ipairs(config.sources) do
      if s:lower():find("nuget.org", 1, true) then
        return nil
      end
    end
    -- nuget.config may call nuget.org something else
    for _, feed in ipairs((require("nuget.feeds").list(vim.fn.getcwd(), config.sources))) do
      if feed.nuget_org then
        return nil
      end
    end
    return "nuget.org is not among `sources`"
  end
  return nil
end

--- Whether the quick checks can run (see why_disabled).
---@param config NugetConfig
---@return boolean
function M.enabled(config)
  return M.why_disabled(config) == nil
end

--- Run `fn(item, done)` over items with at most `limit` in flight; `on_done` after the last.
---@param items any[]
---@param limit integer
---@param fn fun(item: any, done: fun())
---@param on_done fun()
---@return {cancel: fun()}
function M.each_limited(items, limit, fn, on_done)
  local next_index, running, finished, cancelled = 1, 0, 0, false
  local function pump()
    while not cancelled and running < limit and next_index <= #items do
      local item = items[next_index]
      next_index = next_index + 1
      running = running + 1
      fn(item, function()
        running = running - 1
        finished = finished + 1
        if cancelled then
          return
        end
        if finished == #items then
          on_done()
        else
          pump()
        end
      end)
    end
  end
  if #items == 0 then
    vim.schedule(on_done)
  else
    pump()
  end
  return {
    cancel = function()
      cancelled = true
    end,
  }
end

---@class NugetLatestOpts
---@field prerelease boolean
---@field concurrency integer
---@field feed_of fun(id: string): NugetFeed? the feed to ask about a package, from `feeds.of`
---@field on_failed fun(id: string, err: "denied"|"failed")?

--- Latest version of each package on its feed, with every version listed there. Packages without
--- a feed are not asked about at all; those the feed does not have are skipped; those it does not
--- let us see, or could not be asked about, go to `opts.on_failed`.
---@param ids string[]
---@param opts NugetLatestOpts
---@param on_result fun(id: string, latest: string?, versions: string[])
---@param on_done fun()
---@return {cancel: fun()}
function M.latest(ids, opts, on_result, on_done)
  local feeds = require("nuget.feeds")
  ---@type {id: string, feed: NugetFeed}[]
  local asked = {}
  for _, id in ipairs(ids) do
    local feed = opts.feed_of(id)
    if feed then
      table.insert(asked, { id = id, feed = feed })
    end
  end
  return M.each_limited(asked, opts.concurrency, function(item, done)
    local id, feed = item.id, item.feed
    local function answer(data, err)
      -- Only what reads as a version: a feed may answer anything
      local versions = data
        and vim.tbl_filter(function(v)
          return type(v) == "string" and semver.parse(v) ~= nil
        end, type(data.versions) == "table" and data.versions or {})
      local latest = versions and semver.max(versions, opts.prerelease)
      if versions and #versions > 0 then
        on_result(id, latest, versions)
      elseif err and err ~= "missing" and opts.on_failed then
        opts.on_failed(id, err)
      end
      done()
    end
    feeds.resource(feed, "packages", function(base, err)
      if not base then
        -- Later, as a request would: the feed's index may be known already
        return vim.schedule(function()
          answer(nil, err)
        end)
      end
      feeds.get_json(feed, base .. id:lower() .. "/index.json", answer)
    end)
  end, on_done)
end

---@alias NugetAdvisoryDb table<string, {url: string, severity: string, versions: string}[]>

---@type NugetAdvisoryDb?
local db_cache
---@type fun(db: NugetAdvisoryDb?)[]? callers waiting for the download under way
local db_waiting

--- The nuget.org vulnerability database: the base file plus the latest update, merged. It is
--- downloaded once for every caller asking meanwhile, and kept only when complete: nil after a
--- failure, so the next call tries again.
---@param cb fun(db: NugetAdvisoryDb?)
function M.advisories(cb)
  if db_cache then
    return cb(db_cache)
  end
  if db_waiting then
    table.insert(db_waiting, cb)
    return
  end
  db_waiting = { cb }
  local function finish(db)
    db_cache = db
    local cbs = db_waiting or {}
    db_waiting = nil
    for _, fn in ipairs(cbs) do
      fn(db)
    end
  end
  get_json(M.vulnerability_index, function(index)
    if not index then
      return finish(nil)
    end
    local files = {}
    for _, entry in ipairs(index) do
      if entry["@id"] then
        table.insert(files, entry["@id"])
      end
    end
    local db, pending = {}, #files
    if pending == 0 then
      return finish(nil)
    end
    local failed = false
    for _, url in ipairs(files) do
      get_json(url, function(data)
        if not data then
          failed = true
        end
        for id, advisories in pairs(data or {}) do
          local list = db[id:lower()] or {}
          for _, a in ipairs(advisories) do
            local known = vim.iter(list):any(function(x)
              return x.url == a.url
            end)
            if not known then
              table.insert(list, { url = a.url, severity = SEVERITY[a.severity] or "Unknown", versions = a.versions })
            end
          end
          db[id:lower()] = list
        end
        pending = pending - 1
        if pending == 0 then
          finish(not failed and db or nil)
        end
      end)
    end
  end)
end

--- Advisories that apply to one version of a package.
---@param db NugetAdvisoryDb
---@param id string
---@param version string
---@return {severity: string, url: string}[]
function M.vulnerabilities_of(db, id, version)
  local out = {}
  for _, a in ipairs(db[id:lower()] or {}) do
    if semver.in_range(version, a.versions) then
      table.insert(out, { severity = a.severity, url = a.url })
    end
  end
  return out
end

function M.clear_cache()
  db_cache = nil
end

return M
