-- Package metadata from its feed (description, license, dependencies…), which the dotnet CLI
-- does not expose. nuget.org takes two requests per version: the registration leaf, then its
-- catalog entry. On other feeds only the registration index has an address the protocol fixes,
-- and it already holds the metadata of every version, or links the pages that do.
local fast = require("nuget.fast")
local feeds = require("nuget.feeds")
local semver = require("nuget.semver")

local M = {}

M.base = "https://api.nuget.org/v3/registration5-gz-semver2/"

---@class NugetMetadata
---@field id string
---@field version string
---@field title string?
---@field description string?
---@field authors string?
---@field license string?
---@field project_url string?
---@field tags string[]
---@field published string? date, YYYY-MM-DD
---@field listed boolean false when the author unlisted the version
---@field dependencies {framework: string, packages: string[]}[]
---@field deprecation {reasons: string[], alternative: string?, message: string?}?

---@type table<string, NugetMetadata|false>
local cache = {}
---@type table<string, fun(meta: NugetMetadata?)[]>
local waiting = {}

--- A field that should be text, or nil: feeds other than nuget.org write what they like.
---@param v any
---@return string?
local function text(v)
  return type(v) == "string" and v ~= "" and v or nil
end

--- The same for a field shown on one line.
---@param v any
---@return string?
local function line(v)
  local s = text(v)
  s = s and vim.trim((s:gsub("%s+", " ")))
  return s ~= "" and s or nil
end

--- The texts of a list, or of a single text split at `separator`.
---@param v any
---@param separator string?
---@return string[]
local function lines(v, separator)
  if type(v) == "string" then
    v = separator and vim.split(v, separator, { trimempty = true }) or { v }
  end
  local out = {}
  for _, item in ipairs(type(v) == "table" and v or {}) do
    table.insert(out, line(item))
  end
  return out
end

---@param v any
---@return table[]
local function objects(v)
  return vim.tbl_filter(function(item)
    return type(item) == "table"
  end, type(v) == "table" and vim.islist(v) and v or {})
end

---@param entry table catalog entry
---@return NugetMetadata
function M.from_catalog(entry)
  local deps = {}
  for _, group in ipairs(objects(entry.dependencyGroups)) do
    local packages = {}
    for _, d in ipairs(objects(group.dependencies)) do
      local id, range = line(d.id), line(d.range)
      table.insert(packages, id and range and (id .. " " .. range) or id)
    end
    table.insert(deps, { framework = line(group.targetFramework) or "any", packages = packages })
  end
  local license = line(entry.licenseExpression)
  if not license then
    -- Packages that ship their license as a file get this placeholder URL from nuget.org
    local file, url = line(entry.licenseFile), line(entry.licenseUrl)
    if file then
      license = "file in the package (" .. file .. ")"
    elseif url and not url:find("aka.ms/deprecateLicenseUrl", 1, true) then
      license = url
    end
  end
  local authors = table.concat(lines(entry.authors), ", ")
  local published = line(entry.published)
  local deprecation = type(entry.deprecation) == "table" and entry.deprecation or nil
  local alternative = deprecation and deprecation.alternatePackage
  return {
    id = line(entry.id),
    version = line(entry.version),
    title = line(entry.title),
    description = text(entry.description),
    authors = authors ~= "" and authors or nil,
    license = license,
    project_url = line(entry.projectUrl),
    tags = lines(entry.tags, "[%s,]+"),
    published = published and published:sub(1, 10) or nil,
    listed = entry.listed ~= false,
    dependencies = deps,
    deprecation = deprecation and {
      reasons = lines(deprecation.reasons),
      alternative = type(alternative) == "table" and line(alternative.id) or nil,
      message = text(deprecation.message),
    } or nil,
  }
end

---@param id string
---@param version string
---@param done fun(meta: NugetMetadata?, err: "missing"|"denied"|"failed"|nil)
local function from_nuget_org(id, version, done)
  fast.get_json(M.base .. id:lower() .. "/" .. version:lower() .. ".json", function(leaf, err)
    if not leaf or not leaf.catalogEntry then
      return done(nil, err == "missing" and "missing" or "failed")
    end
    -- The registration leaf says whether the version is listed now; its catalog entry may be older
    local function from(entry)
      local meta = M.from_catalog(entry)
      if type(leaf.listed) == "boolean" then
        meta.listed = leaf.listed
      end
      return meta
    end
    if type(leaf.catalogEntry) == "table" then
      return done(from(leaf.catalogEntry))
    end
    fast.get_json(leaf.catalogEntry, function(entry)
      done(entry and from(entry) or nil, not entry and "failed" or nil)
    end)
  end)
end

--- The metadata of a version among the entries of a registration page.
---@param page table
---@param version string
---@return NugetMetadata?
local function in_page(page, version)
  for _, leaf in ipairs(page.items) do
    local entry = leaf.catalogEntry
    if type(entry) == "table" and type(entry.version) == "string" and semver.compare(entry.version, version) == 0 then
      local meta = M.from_catalog(entry)
      if type(leaf.listed) == "boolean" then
        meta.listed = leaf.listed
      end
      return meta
    end
  end
end

--- The page of a registration index that holds a version.
---@param index table
---@param version string
---@return table?
local function page_of(index, version)
  for _, page in ipairs(index.items) do
    local from, to = text(page.lower), text(page.upper)
    if
      (not from or semver.compare(from, version) <= 0)
      and (not to or semver.compare(to, version) >= 0)
      and (page.items or text(page["@id"]))
    then
      return page
    end
  end
end

---@param feed NugetFeed
---@param id string
---@param version string
---@param done fun(meta: NugetMetadata?, err: "missing"|"denied"|"failed"|nil)
local function from_feed(feed, id, version, done)
  -- Not every feed follows the protocol to the letter: what cannot be read is a failure, not an
  -- error in the middle of a callback
  local function read(page)
    local ok, meta = pcall(in_page, page, version)
    if not ok then
      return done(nil, "failed")
    end
    done(meta, not meta and "missing" or nil)
  end
  feeds.resource(feed, "metadata", function(base, no_base)
    if not base then
      return done(nil, no_base)
    end
    feeds.get_json(feed, base .. id:lower() .. "/index.json", function(index, err)
      if not index then
        return done(nil, err)
      end
      local ok, page = pcall(page_of, index, version)
      if not ok then
        return done(nil, "failed")
      elseif not page then
        return done(nil, "missing")
      elseif page.items then
        return read(page)
      end
      feeds.get_json(feed, page["@id"], function(full, page_err)
        if not full then
          return done(nil, page_err)
        end
        read(full)
      end)
    end)
  end)
end

--- Metadata of one version from the package's feed. It is nil when the feed is not known (nothing
--- is asked then), when the feed does not have the version or does not let us see it, and when
--- the request fails: only then `failed` is true. `why` tells the first cases apart from a version
--- that is not there. Only an answer is remembered, so after anything else the next call asks
--- again.
---@param id string
---@param version string
---@param cb fun(meta: NugetMetadata?, failed: boolean?, why: "unknown"|"denied"|"failed"|nil)
---@param feed NugetFeed? from `feeds.of`
function M.fetch(id, version, cb, feed)
  if not feed then
    return cb(nil, false, "unknown")
  end
  local key = feeds.key(feed) .. (id .. "@" .. version):lower()
  if cache[key] ~= nil then
    return cb(cache[key] or nil)
  end
  if waiting[key] then
    table.insert(waiting[key], cb)
    return
  end
  waiting[key] = { cb }
  -- A refresh meanwhile starts new tables: this answer stays with the old ones
  local store, queue = cache, waiting
  local function done(meta, err)
    if not err or err == "missing" then
      store[key] = meta or false
    end
    local cbs = queue[key] or {}
    queue[key] = nil
    for _, fn in ipairs(cbs) do
      fn(meta, err == "failed", err ~= "missing" and err or nil)
    end
  end
  if feed.nuget_org then
    from_nuget_org(id, version, done)
  else
    from_feed(feed, id, version, done)
  end
end

---@param id string
---@param version string?
---@return string
function M.gallery_url(id, version)
  return "https://www.nuget.org/packages/" .. id .. (version and ("/" .. version) or "")
end

function M.clear_cache()
  cache, waiting = {}, {}
end

return M
