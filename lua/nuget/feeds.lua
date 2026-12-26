-- Which feed a package comes from, and requests to that feed.
--
-- The quick checks and the details pane ask one feed about each package: the one it comes from.
-- These requests must never send the id of a private package to nuget.org or to another feed, so
-- when the feed cannot be told nothing is asked, and the dotnet reports, which ask by NuGet's own
-- rules, are the only source.
--
-- nuget.config is read here rather than through `dotnet nuget list source`, which prints neither
-- credentials nor package source mapping. Credentials stay in memory, go to curl through its
-- standard input (its arguments are visible to every process), and only to the feed's own host.
--
-- Opening a project file must be safe in a repository nobody has looked at, and its nuget.config
-- could name any server and ask for any environment variable. So for the versions in project
-- files (`own_only`) only the user's own config gives credentials, and only to the addresses it
-- lists itself. The window runs dotnet, which follows the repository's config anyway.
local fast = require("nuget.fast")
local semver = require("nuget.semver")
local xml = require("nuget.xml")

local M = {}

local uv = vim.uv or vim.loop

---@class NugetFeed
---@field name string as nuget.config calls it
---@field label string the name to show: never a URL, which may hold a secret
---@field url string service index, or a folder
---@field remote boolean false for a folder, or an address that cannot be read: never asked
---@field problem string? why the address cannot be read
---@field nuget_org boolean
---@field auth string? "user:password"
---@field auth_problem string? why the credentials written for it cannot be used

---@class NugetFeedConfig
---@field feeds NugetFeed[] the enabled ones
---@field mapping table<string, string[]>? lower-case feed name → package patterns
---@field packages string the global packages folder
---@field broken string? a config file that could not be read: no feed can be told then
---@field at integer when it was read
---@field routes table<string, {feed: NugetFeed?, why: NugetNoFeed?}> answers of `of`

--- Why there is no feed to ask about a package: its feed is a folder, it cannot be told, or a
--- config file cannot be read.
---@alias NugetNoFeed "folder"|"unknown"|"config"

local NUGET_ORG_INDEX = "https://api.nuget.org/v3/index.json"

---@type NugetFeed
M.nuget_org = { name = "nuget.org", label = "nuget.org", url = NUGET_ORG_INDEX, remote = true, nuget_org = true }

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

--- The folder NuGet takes as home.
---@return string
local function home_folder()
  return uv.os_getenv("DOTNET_CLI_HOME") or uv.os_homedir() or ""
end

--- The config files that apply to a folder, the farthest first: machine, user, then every
--- folder from the root down to it.
---@param dir string
---@return string[] own the machine's and the user's
---@return string[] near those of the folder and the ones above it
---@return string user_file
local function config_files(dir)
  local home = home_folder()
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
  return files, near, user_file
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
  -- A user and password inside the URL are credentials like the others
  local before, userinfo, after = url:match("^(%a+://)([^/?#]*)@(.*)$")
  local auth
  if before then
    url = before .. after
    auth = userinfo:gsub("%%(%x%x)", function(hex)
      return string.char(tonumber(hex, 16))
    end)
  end
  local _, host = origin(url)
  local feed = { name = name, label = name, url = url, remote = host ~= nil, nuget_org = false }
  if name:find("://", 1, true) then
    feed.label = host or "a feed without a name"
  end
  if host and (host == "nuget.org" or host:sub(-10) == ".nuget.org") then
    feed.url, feed.nuget_org = NUGET_ORG_INDEX, true
  elseif host then
    feed.auth = auth
  end
  return feed
end

--- The credentials in NuGetPackageSourceCredentials_<name>, which NuGet prefers to the files:
--- "Username=…;Password=…", then maybe ";ValidAuthenticationTypes=…". The password may have a `;`.
---@param name string
---@return table<string, string>?
local function env_credentials(name)
  local env = uv.os_getenv("NuGetPackageSourceCredentials_" .. name)
  local lower = env and env:lower()
  local _, user_from = (lower or ""):find("^%s*username=")
  local user_to, password_from = (lower or ""):find(";%s*password=")
  if not env or not user_from or not user_to then
    return nil
  end
  local types_at, types_from = lower:find(";%s*validauthenticationtypes=[^;]*$")
  if types_at then
    types_from = lower:find("=", types_at, true)
  end
  return {
    username = env:sub(user_from + 1, user_to - 1),
    cleartextpassword = env:sub(password_from + 1, types_at and types_at - 1 or nil),
    validauthenticationtypes = types_from and env:sub(types_from + 1) or nil,
    literal = "yes",
  }
end

--- Give a feed the credentials written for it, or the reason they cannot be used.
---@param feed NugetFeed
---@param values table<string, string>? by lower-case key, from packageSourceCredentials
local function set_credentials(feed, values)
  values = env_credentials(feed.name) or values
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
    local user, password = values.username or "", values.cleartextpassword
    local no_user, no_password
    if not values.literal then
      user, no_user = expand(user)
      password, no_password = expand(password)
    end
    local missing = no_user or no_password
    if missing then
      feed.auth_problem = ("its credentials use the variable %s, which is not set"):format(missing)
    else
      feed.auth = user .. ":" .. password
    end
  end
end

--- A config file as UTF-8: NuGet also reads UTF-16, which some editors write.
---@param text string
---@return string?
local function as_utf8(text)
  local mark = text:sub(1, 2)
  if mark == "\255\254" or mark == "\254\255" then
    return vim.iconv(text:sub(3), mark == "\255\254" and "utf-16le" or "utf-16be", "utf-8")
  end
  return text
end

---@class NugetFeedSettings what the config files say, before the feeds are made from it
---@field names string[] lower-case, in order
---@field sources table<string, {name: string, url: string, missing: string?}> by lower-case name
---@field disabled table<string, true> by name as written, as NuGet compares them
---@field credentials table<string, table<string, string>> by lower-case name
---@field mapping table<string, string[]> by lower-case name
---@field packages string?

--- Add what a config file says to what the farther ones said.
---@param s NugetFeedSettings
---@param file string
---@param own_only boolean? leave out credentials and environment variables
local function merge_file(s, file, own_only)
  local text = as_utf8(assert(xml.read(file)))
  local found = assert(text and elements(text))
  local mapped_feed
  for _, e in ipairs(found) do
    local section, inside = (e.path[2] or ""):lower(), e.path[3]
    local tag, key, value = e.name:lower(), e.attrs.key, e.attrs.value
    if section == "packagesources" then
      if tag == "clear" then
        s.names, s.sources = {}, {}
      elseif key then
        local name = key:lower()
        if tag == "remove" or (tag == "add" and value and not s.sources[name]) then
          s.names = vim.tbl_filter(function(other)
            return other ~= name
          end, s.names)
        end
        if tag == "remove" then
          s.sources[name] = nil
        elseif tag == "add" and value then
          if not s.sources[name] then
            table.insert(s.names, name)
          end
          local url, missing = value, nil
          if not own_only then
            url, missing = expand(value)
          elseif value:find("%%[%w_]+%%") then
            missing = value:match("%%([%w_]+)%%")
          end
          s.sources[name] = { name = key, url = url, missing = missing }
        end
      end
    elseif section == "disabledpackagesources" then
      -- A nearer "false" does not enable a source again, only <clear /> does
      if tag == "clear" then
        s.disabled = {}
      elseif tag == "add" and key and (value or ""):lower() == "true" then
        s.disabled[key] = true
      end
    elseif section == "packagesourcecredentials" and not own_only then
      if not inside and tag == "clear" then
        s.credentials = {}
      elseif not inside then
        s.credentials[decode_name(e.name):lower()] = {}
      elseif key and value then
        local values = s.credentials[decode_name(inside):lower()]
        if values then
          values[key:lower()] = value
        end
      end
    elseif section == "packagesourcemapping" then
      if tag == "clear" and not inside then
        s.mapping = {}
      elseif tag == "packagesource" and key then
        mapped_feed = {}
        s.mapping[key:lower()] = mapped_feed
      elseif tag == "package" and e.attrs.pattern and mapped_feed then
        table.insert(mapped_feed, e.attrs.pattern:lower())
      end
    elseif section == "config" and key and key:lower() == "globalpackagesfolder" and value then
      local path = expand(value)
      local absolute = path:match("^[/\\~]") or path:match("^%a:")
      s.packages = absolute and path or (vim.fs.dirname(file) .. "/" .. path)
    end
  end
end

---@param dir string
---@param own_only boolean?
---@return NugetFeedConfig
local function read_config(dir, own_only)
  local own, near, user_file = config_files(dir)
  ---@type NugetFeedSettings
  local s = { names = {}, sources = {}, disabled = {}, credentials = {}, mapping = {} }
  if not uv.fs_stat(user_file) then
    -- NuGet writes this one the first time it runs
    s.names, s.sources = { "nuget.org" }, { ["nuget.org"] = { name = "nuget.org", url = NUGET_ORG_INDEX } }
  end
  local broken
  local function merge(files, restricted)
    for _, file in ipairs(files) do
      -- The text may be anything: whatever goes wrong with it, the file could not be read
      if not pcall(merge_file, s, file, restricted) then
        broken = broken or file
      end
    end
  end
  merge(own)
  local own_urls, own_url_of = {}, {}
  for name, source in pairs(s.sources) do
    local url = normalized(source.url)
    own_urls[url], own_url_of[name] = true, url
  end
  --- Whether the user's credentials for a name may go to an address: one the user's config lists,
  --- also under another name (a repository often has its own for the same feed), but not the
  --- address of a feed for the credentials of another.
  local function is_own(name, url)
    return own_urls[url] == true and (own_url_of[name] or url) == url
  end
  merge(near, own_only)

  local feeds = {}
  for _, name in ipairs(s.names) do
    local source = s.sources[name]
    if not s.disabled[source.name] then
      local feed = new_feed(source.name, source.url)
      if source.missing then
        feed.remote, feed.nuget_org, feed.auth = false, false, nil
        feed.problem = own_only and "its address uses an environment variable"
          or ("its address uses the variable %s, which is not set"):format(source.missing)
      elseif feed.remote and not feed.nuget_org then
        if not own_only or is_own(name, normalized(source.url)) then
          set_credentials(feed, s.credentials[name])
        end
      end
      table.insert(feeds, feed)
    end
  end
  return {
    feeds = feeds,
    mapping = next(s.mapping) and s.mapping or nil,
    packages = vim.fs.normalize(uv.os_getenv("NUGET_PACKAGES") or s.packages or (home_folder() .. "/.nuget/packages")),
    broken = broken,
    at = uv.now(),
    routes = {},
  }
end

--- What nuget.config says for a folder.
---@param dir string
---@param own_only boolean? credentials only from the user's own config
---@return NugetFeedConfig
function M.config(dir, own_only)
  dir = vim.fs.normalize(vim.fn.fnamemodify(dir, ":p")):gsub("(.)/$", "%1")
  local key = dir .. (own_only and "\n" or "")
  local known = configs[key]
  if not known or uv.now() - known.at > CONFIG_MS then
    known = read_config(dir, own_only)
    configs[key] = known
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
---@param own_only boolean? see `config`
---@return NugetFeed[] feeds, string? broken a config file that could not be read
function M.list(dir, sources, own_only)
  local conf = M.config(dir, own_only)
  return in_use(conf, sources), conf.broken
end

---------------------------------------------------------------------------
-- The feed of a package
---------------------------------------------------------------------------

--- Every feed a package may come from, in use or not, each address once.
---@param conf NugetFeedConfig
---@param used NugetFeed[]
---@return NugetFeed[]
local function all_feeds(conf, used)
  local out, seen = {}, {}
  for _, list in ipairs({ used, conf.feeds }) do
    for _, feed in ipairs(list) do
      local url = normalized(feed.url)
      if not seen[url] then
        seen[url] = true
        table.insert(out, feed)
      end
    end
  end
  return out
end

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

---@param conf NugetFeedConfig
---@param id string lower-case
---@param sources string[]?
---@return NugetFeed? feed, NugetNoFeed? why
local function route(conf, id, sources)
  local used = in_use(conf, sources)
  -- What makes a feed the only one is what is configured: leaving a feed out of `sources` does
  -- not make its packages come from the others
  local candidates = all_feeds(conf, used)
  if conf.mapping then
    candidates = all_feeds({ feeds = {} }, mapped(conf.mapping, vim.list_extend(vim.list_slice(used), conf.feeds), id))
  end
  local feed, downloaded
  if not (conf.mapping and #candidates == 1) then
    feed, downloaded = downloaded_from(conf, candidates, id)
  end
  if not feed and not downloaded and #candidates == 1 then
    feed = candidates[1]
  end
  if not feed then
    return nil, "unknown"
  elseif not vim.tbl_contains(used, feed) then
    return nil, "unknown"
  elseif not feed.remote then
    return nil, "folder"
  end
  return feed
end

--- The feed to ask about a package. Nil when nothing may be asked, and then `why` says the
--- reason: the feed cannot be told or is not in use, it is a folder, or a config file cannot be
--- read. In order: package source mapping, the feed it was downloaded from, the only feed there is
--- (when it was not downloaded from somewhere else).
---@param id string
---@param dir string folder whose nuget.config applies: the project's
---@param sources string[]? the `sources` option
---@param own_only boolean? see `config`
---@return NugetFeed? feed, NugetNoFeed? why
function M.of(id, dir, sources, own_only)
  local conf = M.config(dir, own_only)
  if conf.broken then
    return nil, "config"
  end
  -- The id ends up in a path and in a URL
  if id == "" or id:find("[/\\%s?#%%]") or id:find("..", 1, true) then
    return nil, "unknown"
  end
  id = id:lower()
  local key = id .. "|" .. table.concat(sources or {}, "|")
  if not conf.routes[key] then
    local feed, why = route(conf, id, sources)
    conf.routes[key] = { feed = feed, why = why }
  end
  return conf.routes[key].feed, conf.routes[key].why
end

--- The feed a search result names: dotnet gives the name, or the URL of a source without one.
---@param name string
---@param dir string
---@param sources string[]?
---@return NugetFeed?
function M.named(name, dir, sources)
  local url = normalized(new_feed(name, name).url)
  return vim.iter((M.list(dir, sources))):find(function(feed)
    return feed.remote and (feed.name:lower() == name:lower() or normalized(feed.url) == url)
  end)
end

--- What tells the answers of a feed from those of another one, or of the same with other
--- credentials. In memory only: it holds the credentials.
---@param feed NugetFeed
---@return string
function M.key(feed)
  return feed.url .. "\n" .. (feed.auth or "") .. "\n"
end

--- Why nothing is known about a package, for the user.
---@param why NugetNoFeed|"denied"|"failed"
---@param feed NugetFeed?
---@return string
function M.explain(why, feed)
  if why == "folder" then
    return "Its feed is a folder, which only dotnet reads"
  elseif why == "config" then
    return "nuget.config could not be read: see :checkhealth nuget"
  elseif why == "denied" then
    return ("%s does not let nuget.nvim in: see :checkhealth nuget"):format(feed and feed.label or "Its feed")
  elseif why == "failed" then
    return ("%s could not be reached: r to try again"):format(feed and feed.label or "Its feed")
  end
  return "Its feed is not known: restore it, or map it in nuget.config"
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

--- The service index of a feed, asked once for the session. A feed that could not be reached is
--- asked again after a while; a refusal is kept until a refresh.
---@param feed NugetFeed
---@param cb fun(index: NugetFeedIndex)
local function service_index(feed, cb)
  local key = M.key(feed)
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

--- Up to `limit` packages in the global packages folder that come from a feed.
---@param feed NugetFeed
---@param dir string
---@param sources string[]?
---@param limit integer
---@return string[]
local function samples(feed, dir, sources, limit)
  local out = {}
  for id in vim.fs.dir(M.config(dir).packages) do
    if #out == limit then
      break
    end
    local found = M.of(id, dir, sources)
    -- The only feed there is gets every id: that one of its packages was downloaded matters
    if found and M.key(found) == M.key(feed) then
      table.insert(out, id)
    end
  end
  return out
end

--- Whether a feed answers, for `:checkhealth`: its service index, then the versions of a few
--- packages downloaded from it. Nothing is said when all is well.
---@param feed NugetFeed
---@param dir string
---@param sources string[]?
---@param cb fun(why: string?, no_details: string?) why it cannot be asked; why only details are missing
function M.probe(feed, dir, sources, cb)
  local function refused()
    return feed.auth_problem
      or (feed.auth and "the feed refused its credentials")
      or "nuget.config has no credentials for it (credential providers are not used)"
  end
  local function elsewhere(base)
    local scheme, host = origin(base)
    local feed_scheme, feed_host = origin(feed.url)
    return feed.auth ~= nil and (scheme ~= feed_scheme or host ~= feed_host)
  end
  M.resource(feed, "packages", function(base, err)
    if err == "denied" then
      return cb(refused())
    elseif err == "missing" then
      return cb("its address has no NuGet V3 index, or one that does not list package versions")
    elseif not base then
      return cb("it could not be reached, or did not answer as a NuGet V3 feed")
    end
    M.resource(feed, "metadata", function(metadata)
      local no_details = not metadata and "it does not offer package metadata" or nil
      local ids = samples(feed, dir, sources, 3)
      local function try(i, last)
        if not ids[i] then
          return cb(last, no_details)
        end
        M.get(feed, base .. ids[i] .. "/index.json", function(body, get_err)
          if body or get_err == "missing" then
            return cb(nil, no_details)
          elseif get_err == "denied" and elsewhere(base) then
            return cb("its packages are on another host, which is not sent the credentials")
          end
          try(i + 1, get_err == "denied" and refused() or "its packages could not be read")
        end)
      end
      try(1)
    end)
  end)
end

--- Forget what the config files and the feeds said, so the next request asks again.
function M.clear_cache()
  configs, indexes, waiting = {}, {}, {}
end

return M
