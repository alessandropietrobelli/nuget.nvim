-- Which feed a package comes from, and requests to that feed.
--
-- The quick checks and the details pane ask one feed about each package: the one it comes from.
-- The id of a private package must never reach nuget.org or another feed, so when the feed
-- cannot be told nothing is asked, and the dotnet reports, which ask by NuGet's own rules, are
-- the only source.
--
-- nuget.config is read here rather than through `dotnet nuget list source`, which prints neither
-- credentials nor package source mapping. Credentials stay in memory, go to curl through its
-- standard input (its arguments are visible to every process), and only to the feed's own host.
local fast = require("nuget.fast")
local semver = require("nuget.semver")
local xml = require("nuget.xml")

local M = {}

local uv = vim.uv or vim.loop

---@class NugetFeed
---@field name string as nuget.config calls it
---@field url string service index, or a folder
---@field remote boolean false for a folder, which is never asked
---@field nuget_org boolean
---@field auth string? "user:password"
---@field auth_problem string? why the credentials written for it cannot be used

---@class NugetFeedConfig
---@field feeds NugetFeed[] the enabled ones
---@field mapping table<string, string[]>? lower-case feed name → package patterns
---@field packages string the global packages folder
---@field broken string? a config file that could not be read: no feed can be told then
---@field at integer when it was read
---@field routes table<string, NugetFeed|false> answers of `of`

local NUGET_ORG_INDEX = "https://api.nuget.org/v3/index.json"

---@type NugetFeed
M.nuget_org = { name = "nuget.org", url = NUGET_ORG_INDEX, remote = true, nuget_org = true }

--- How long the config files and the routes read from disk are kept: long enough to draw a file
--- full of packages, short enough to notice a restore or an edited nuget.config.
local CONFIG_MS = 5000
--- How long a feed that could not be reached is left alone, so that a list of packages does not
--- wait for one timeout each.
local RETRY_MS = 30000

---@type table<string, NugetFeedConfig>
local configs = {}
---@alias NugetFeedIndex {resources: table[]?, err: "missing"|"denied"|"failed"|nil, at: integer}
---@type table<string, NugetFeedIndex>
local indexes = {}
---@type table<string, fun(index: NugetFeedIndex)[]>
local waiting = {}

---------------------------------------------------------------------------
-- Reading nuget.config
---------------------------------------------------------------------------

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

---@param s string
---@return string
local function decode_entities(s)
  return (
    s:gsub("&(#?)([%w]+);", function(hash, name)
      if hash == "" then
        return ENTITIES[name]
      end
      local code = name:match("^[xX]") and tonumber(name:sub(2), 16) or tonumber(name)
      return code and vim.fn.nr2char(code, true)
    end)
  )
end

--- The elements of an XML text in document order, each with the names of those around it. Nil
--- when the text is not well formed.
---@param text string
---@return {name: string, attrs: table<string, string>, path: string[]}[]?
local function elements(text)
  local out, stack, pos = {}, {}, 1
  while true do
    local lt = text:find("<", pos, true)
    if not lt then
      break
    end
    if text:sub(lt, lt + 3) == "<!--" then
      local _, stop = text:find("-->", lt + 4, true)
      if not stop then
        return nil
      end
      pos = stop + 1
    elseif text:find("^<[?!]", lt) then
      local gt = text:find(">", lt, true)
      if not gt then
        return nil
      end
      pos = gt + 1
    else
      local closing, name, at = text:match("^<(/?)([^%s/>]+)()", lt)
      if not name then
        return nil
      end
      local attrs = {}
      while true do
        at = text:match("^%s*()", at)
        local key, quote, from = text:match("^([^%s=/>]+)%s*=%s*([\"'])()", at)
        if not key then
          break
        end
        local close = text:find(quote, from, true)
        if not close then
          return nil
        end
        attrs[key:lower()] = decode_entities(text:sub(from, close - 1))
        at = close + 1
      end
      local empty, stop = text:match("^(/?)>()", at)
      if not stop then
        return nil
      end
      if closing == "/" then
        if table.remove(stack) ~= name then
          return nil
        end
      else
        table.insert(out, { name = name, attrs = attrs, path = vim.list_slice(stack) })
        if empty == "" then
          table.insert(stack, name)
        end
      end
      pos = stop
    end
  end
  return #stack == 0 and #out > 0 and out or nil
end

--- Replace `%NAME%` with the environment variable, as NuGet does on every system.
---@param s string
---@return string value, string? missing the first variable that is not set
local function expand(s)
  local missing
  local value = s:gsub("%%([%w_]+)%%", function(name)
    local v = uv.os_getenv(name)
    if not v then
      missing = missing or name
    end
    return v
  end)
  return value, missing
end

--- An element named after a feed writes the characters XML does not allow as `_x0020_`.
---@param s string
---@return string
local function decode_name(s)
  return (s:gsub("_x(%x%x%x%x)_", function(hex)
    return vim.fn.nr2char(tonumber(hex, 16), true)
  end))
end

--- The config files that apply to a folder, the farthest first: machine, user, then every
--- folder from the root down to it.
---@param dir string
---@return string[] files, string user_file
local function config_files(dir)
  local home = uv.os_homedir() or ""
  local files = {}
  local function add_folder(folder)
    local found = vim.fn.globpath(vim.fn.escape(folder, "\\,*?[{"), "**/*.[cC]onfig", true, true)
    table.sort(found)
    vim.list_extend(files, found)
  end
  local user_file, user_folder
  if vim.fn.has("win32") == 1 then
    local machine = uv.os_getenv("ProgramFiles(x86)") or uv.os_getenv("ProgramFiles")
    if machine then
      add_folder(machine .. "/NuGet/Config")
    end
    local appdata = uv.os_getenv("APPDATA") or (home .. "/AppData/Roaming")
    user_file, user_folder = appdata .. "/NuGet/NuGet.Config", appdata .. "/NuGet/config"
  else
    add_folder(vim.fn.has("mac") == 1 and "/Library/Application Support/NuGet/Config" or "/etc/opt/NuGet/Config")
    user_file, user_folder = home .. "/.nuget/NuGet/NuGet.Config", home .. "/.nuget/config"
  end
  add_folder(user_folder)
  if uv.fs_stat(user_file) then
    table.insert(files, user_file)
  end
  local near, folder = {}, dir
  while folder do
    for _, name in ipairs({ "nuget.config", "NuGet.config", "NuGet.Config" }) do
      if uv.fs_stat(folder .. "/" .. name) then
        table.insert(near, 1, folder .. "/" .. name)
        break
      end
    end
    local parent = vim.fs.dirname(folder)
    folder = parent ~= folder and parent or nil
  end
  return vim.list_extend(files, near), user_file
end

---@param url string
---@return string? scheme, string? host with its port, unless it is the scheme's own
local function origin(url)
  local scheme, host = url:match("^(%a+)://([^/?#]+)")
  if not scheme then
    return nil
  end
  scheme, host = scheme:lower(), host:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil
  end
  return scheme, (host:gsub(scheme == "https" and ":443$" or ":80$", ""))
end

--- Same feed, however its URL is written.
---@param url string
---@return string
local function normalized(url)
  return (url:lower():gsub("/+$", ""))
end

---@param name string
---@param url string
---@return NugetFeed
local function new_feed(name, url)
  local _, host = origin(url)
  if host and (host == "nuget.org" or host:sub(-10) == ".nuget.org") then
    return { name = name, url = NUGET_ORG_INDEX, remote = true, nuget_org = true }
  end
  return { name = name, url = url, remote = host ~= nil, nuget_org = false }
end

--- Give a feed the credentials written for it, or the reason they cannot be used.
---@param feed NugetFeed
---@param values table<string, string>? by lower-case key, from packageSourceCredentials
local function set_credentials(feed, values)
  -- NuGet prefers this variable to the file
  local env = uv.os_getenv("NuGetPackageSourceCredentials_" .. feed.name)
  if env then
    values = {}
    for key, value in env:gmatch("%s*(%w+)%s*=([^;]*)") do
      values[key:lower() == "password" and "cleartextpassword" or key:lower()] = value
    end
  end
  if not values then
    return
  end
  local types = values.validauthenticationtypes
  if types and not types:lower():find("basic", 1, true) then
    feed.auth_problem = "its credentials are not for basic authentication"
  elseif not values.cleartextpassword then
    feed.auth_problem = values.password and "its password is encrypted, which only NuGet can read"
      or "its credentials have no password"
  else
    local user, no_user = expand(values.username or "")
    local password, no_password = expand(values.cleartextpassword)
    local missing = no_user or no_password
    if missing then
      feed.auth_problem = ("its credentials use the variable %s, which is not set"):format(missing)
    else
      feed.auth = user .. ":" .. password
    end
  end
end

---@param dir string
---@return NugetFeedConfig
local function read_config(dir)
  local files, user_file = config_files(dir)
  local order, urls = {}, {}
  local disabled, credentials, mapping = {}, {}, {}
  local packages, broken, mapped_feed
  local function add_source(name, url)
    if not urls[name] then
      table.insert(order, name)
    end
    urls[name] = url
  end
  if not uv.fs_stat(user_file) then
    -- NuGet writes this one the first time it runs
    add_source("nuget.org", NUGET_ORG_INDEX)
  end
  for _, file in ipairs(files) do
    local text = xml.read(file)
    local found = text and elements(text)
    if not found then
      broken = broken or file
    end
    for _, e in ipairs(found or {}) do
      local section, inside = (e.path[2] or ""):lower(), e.path[3]
      local tag, key, value = e.name:lower(), e.attrs.key, e.attrs.value
      if section == "packagesources" then
        if tag == "clear" then
          order, urls = {}, {}
        elseif tag == "remove" and key then
          urls[key] = nil
          order = vim.tbl_filter(function(name)
            return name ~= key
          end, order)
        elseif tag == "add" and key and value then
          add_source(key, (expand(value)))
        end
      elseif section == "disabledpackagesources" then
        if tag == "clear" then
          disabled = {}
        elseif tag == "add" and key then
          disabled[key:lower()] = (value or ""):lower() == "true"
        end
      elseif section == "packagesourcecredentials" then
        if not inside then
          if tag == "clear" then
            credentials = {}
          else
            credentials[decode_name(e.name):lower()] = {}
          end
        elseif key and value then
          credentials[decode_name(inside):lower()][key:lower()] = value
        end
      elseif section == "packagesourcemapping" then
        if tag == "clear" and not inside then
          mapping = {}
        elseif tag == "packagesource" and key then
          mapped_feed = {}
          mapping[key:lower()] = mapped_feed
        elseif tag == "package" and e.attrs.pattern and mapped_feed then
          table.insert(mapped_feed, e.attrs.pattern:lower())
        end
      elseif section == "config" and key and key:lower() == "globalpackagesfolder" and value then
        local path = expand(value)
        local absolute = path:match("^[/\\~]") or path:match("^%a:")
        packages = absolute and path or (vim.fs.dirname(file) .. "/" .. path)
      end
    end
    mapped_feed = nil
  end
  local feeds = {}
  for _, name in ipairs(order) do
    if not disabled[name:lower()] then
      local feed = new_feed(name, urls[name])
      if feed.remote and not feed.nuget_org then
        set_credentials(feed, credentials[name:lower()])
      end
      table.insert(feeds, feed)
    end
  end
  return {
    feeds = feeds,
    mapping = next(mapping) and mapping or nil,
    packages = vim.fs.normalize(
      uv.os_getenv("NUGET_PACKAGES") or packages or ((uv.os_homedir() or "") .. "/.nuget/packages")
    ),
    broken = broken,
    at = uv.now(),
    routes = {},
  }
end

--- What nuget.config says for a folder.
---@param dir string
---@return NugetFeedConfig
function M.config(dir)
  dir = vim.fs.normalize(vim.fn.fnamemodify(dir, ":p")):gsub("(.)/$", "%1")
  local known = configs[dir]
  if not known or uv.now() - known.at > CONFIG_MS then
    known = read_config(dir)
    configs[dir] = known
  end
  return known
end

--- The feeds in use: all the enabled ones, or those `sources` names, by name or URL.
---@param conf NugetFeedConfig
---@param sources string[]?
---@return NugetFeed[]
local function in_use(conf, sources)
  if not sources then
    return conf.feeds
  end
  local out = {}
  for _, source in ipairs(sources) do
    local wanted = new_feed(source, source)
    local found = vim.iter(conf.feeds):find(function(feed)
      return feed.name:lower() == source:lower() or normalized(feed.url) == normalized(wanted.url)
    end)
    if found or wanted.remote then
      table.insert(out, found or wanted)
    end
  end
  return out
end

---@param dir string
---@param sources string[]? the `sources` option
---@return NugetFeed[] feeds, string? broken a config file that could not be read
function M.list(dir, sources)
  local conf = M.config(dir)
  return in_use(conf, sources), conf.broken
end

---------------------------------------------------------------------------
-- The feed of a package
---------------------------------------------------------------------------

--- The feeds package source mapping gives a package to: those with the most specific pattern,
--- the id itself or else the longest prefix.
---@param mapping table<string, string[]>
---@param feeds NugetFeed[]
---@param id string lower-case
---@return NugetFeed[]
local function mapped(mapping, feeds, id)
  local best, out = -1, {}
  -- Every pattern counts, also those of a feed that is not in use: the package is its own
  for name, patterns in pairs(mapping) do
    for _, pattern in ipairs(patterns) do
      local prefix = pattern:match("^(.*)%*$")
      local rank = pattern == id and math.huge or prefix and id:sub(1, #prefix) == prefix and #prefix or -1
      if rank > best then
        best, out = rank, {}
      end
      if rank >= 0 and rank == best then
        out[name] = true
      end
    end
  end
  return vim.tbl_filter(function(feed)
    return out[feed.name:lower()] == true
  end, feeds)
end

--- The feed a package in the global packages folder was downloaded from, which NuGet writes next
--- to it. With several versions the newest one from a feed in use counts: a version packed
--- locally says nothing about the others.
---@param conf NugetFeedConfig
---@param feeds NugetFeed[]
---@param id string lower-case
---@return NugetFeed? feed, boolean downloaded whether any version is in the folder
local function downloaded_from(conf, feeds, id)
  local folder = conf.packages .. "/" .. id
  local versions = {}
  for name, kind in vim.fs.dir(folder) do
    if kind == "directory" or kind == "link" then
      table.insert(versions, name)
    end
  end
  local any = false
  for _, version in ipairs(semver.sort_desc(versions)) do
    local text = xml.read(("%s/%s/.nupkg.metadata"):format(folder, version))
    local ok, data = pcall(vim.json.decode, text or "")
    local source = ok and type(data) == "table" and data.source
    if type(source) == "string" then
      any = true
      -- The packages that come with the SDK (FSharp.Core) are nuget.org's
      local with_sdk = source:gsub("\\", "/"):find("/library%-packs/?$") ~= nil
      local url = normalized(with_sdk and NUGET_ORG_INDEX or new_feed("", source).url)
      for _, feed in ipairs(feeds) do
        if feed.remote and normalized(feed.url) == url then
          return feed, true
        end
      end
    end
  end
  return nil, any
end

--- The feed to ask about a package, or nil when it cannot be told or is a folder: then nothing
--- may be asked. In order: package source mapping, the feed it was downloaded from, the only
--- feed there is.
---@param id string
---@param dir string folder whose nuget.config applies: the project's
---@param sources string[]? the `sources` option
---@return NugetFeed?
function M.of(id, dir, sources)
  local conf = M.config(dir)
  -- The id ends up in a path and in a URL
  if conf.broken or id == "" or id:find("[/\\%s?#%%]") or id:find("..", 1, true) then
    return nil
  end
  id = id:lower()
  local key = id .. "|" .. table.concat(sources or {}, "|")
  if conf.routes[key] == nil then
    local feeds = in_use(conf, sources)
    if conf.mapping then
      feeds = mapped(conf.mapping, feeds, id)
    end
    local feed, downloaded
    if not (conf.mapping and #feeds == 1) then
      feed, downloaded = downloaded_from(conf, feeds, id)
    end
    if not feed and not downloaded and #feeds == 1 then
      feed = feeds[1]
    end
    conf.routes[key] = feed and feed.remote and feed or false
  end
  return conf.routes[key] or nil
end

--- The feed a search result names.
---@param name string
---@param dir string
---@param sources string[]?
---@return NugetFeed?
function M.named(name, dir, sources)
  return vim.iter((M.list(dir, sources))):find(function(feed)
    return feed.remote and feed.name:lower() == name:lower()
  end)
end

---------------------------------------------------------------------------
-- Requests
---------------------------------------------------------------------------

--- GET a document of a feed, as `fast.get` does, with the feed's credentials when it is on the
--- feed's own host. "denied" is a private feed refusing them, or asking for some.
---@param feed NugetFeed
---@param url string
---@param cb fun(body: string?, err: "missing"|"denied"|"failed"|nil)
function M.get(feed, url, cb)
  local scheme, host = origin(url)
  if not scheme then
    return vim.schedule(function()
      cb(nil, "failed")
    end)
  end
  local feed_scheme, feed_host = origin(feed.url)
  local own = scheme == feed_scheme and host == feed_host
  fast.get(url, function(body, err)
    -- nuget.org is public: there it is a proxy refusing, which may pass
    cb(body, err == "denied" and feed.nuget_org and "failed" or err)
  end, own and feed.auth or nil)
end

---@param feed NugetFeed
---@param url string
---@param cb fun(data: table?, err: "missing"|"denied"|"failed"|nil)
function M.get_json(feed, url, cb)
  M.get(feed, url, function(body, err)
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

--- The service index of a feed, asked once for the session. A failure is kept for a while.
---@param feed NugetFeed
---@param cb fun(index: NugetFeedIndex)
local function service_index(feed, cb)
  local key = feed.url .. "\n" .. (feed.auth or "")
  local known = indexes[key]
  if known and (known.err ~= "failed" or uv.now() - known.at < RETRY_MS) then
    return cb(known)
  end
  if waiting[key] then
    table.insert(waiting[key], cb)
    return
  end
  waiting[key] = { cb }
  -- A refresh meanwhile starts new tables: this answer stays with the old ones
  local store, queue = indexes, waiting
  M.get_json(feed, feed.url, function(data, err)
    local resources = data and data.resources
    local index = { at = uv.now(), err = err }
    if type(resources) == "table" then
      index.resources = resources
    elseif not err then
      index.err = "failed"
    end
    store[key] = index
    local cbs = queue[key] or {}
    queue[key] = nil
    for _, fn in ipairs(cbs) do
      fn(index)
    end
  end)
end

--- Resource types of each kind, the best first. Registrations differ in whether they include
--- SemVer 2.0.0 versions.
local RESOURCES = {
  packages = { "PackageBaseAddress/3.0.0" },
  metadata = {
    "RegistrationsBaseUrl/3.6.0",
    "RegistrationsBaseUrl/Versioned",
    "RegistrationsBaseUrl/3.4.0",
    "RegistrationsBaseUrl/3.0.0-rc",
    "RegistrationsBaseUrl/3.0.0-beta",
    "RegistrationsBaseUrl",
  },
}

--- The base URL of a feed's resource, with its final slash. "missing" when the feed does not
--- offer it.
---@param feed NugetFeed
---@param kind "packages"|"metadata"
---@param cb fun(base: string?, err: "missing"|"denied"|"failed"|nil)
function M.resource(feed, kind, cb)
  if feed.nuget_org then
    return cb(kind == "packages" and fast.flat_container or require("nuget.registry").base)
  end
  service_index(feed, function(index)
    if not index.resources then
      return cb(nil, index.err)
    end
    for _, wanted in ipairs(RESOURCES[kind]) do
      for _, r in ipairs(index.resources) do
        local types = type(r) == "table" and r["@type"]
        types = type(types) == "table" and types or { types }
        if type(r["@id"]) == "string" and vim.tbl_contains(types, wanted) then
          return cb((r["@id"]:gsub("/+$", "")) .. "/")
        end
      end
    end
    cb(nil, "missing")
  end)
end

--- Whether a feed answers the quick checks, for `:checkhealth`: nil when it does, else why not.
---@param feed NugetFeed
---@param cb fun(why: string?)
function M.probe(feed, cb)
  M.resource(feed, "packages", function(_, err)
    if err == "denied" then
      local why = feed.auth_problem
        or (feed.auth and "the feed refused its credentials")
        or "nuget.config has no credentials for it (credential providers are not used)"
      return cb(why)
    end
    cb(
      err == "missing" and "it is not a NuGet V3 feed"
        or err and "it could not be reached, or did not answer as a NuGet V3 feed"
        or nil
    )
  end)
end

--- Forget what the config files and the feeds said, so the next request asks again.
function M.clear_cache()
  configs, indexes, waiting = {}, {}, {}
end

return M
