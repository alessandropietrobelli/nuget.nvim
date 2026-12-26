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

---@param entry table catalog entry
---@return NugetMetadata
function M.from_catalog(entry)
  local tags = entry.tags
  if type(tags) == "string" then
    tags = vim.split(tags, "[%s,]+", { trimempty = true })
  end
  local deps = {}
  for _, group in ipairs(entry.dependencyGroups or {}) do
    local packages = {}
    for _, d in ipairs(group.dependencies or {}) do
      table.insert(packages, d.range and (d.id .. " " .. d.range) or d.id)
    end
    table.insert(deps, { framework = group.targetFramework or "any", packages = packages })
  end
  local authors = entry.authors
  if type(authors) == "table" then
    authors = table.concat(authors, ", ")
  end
  local license = entry.licenseExpression
  if not license or license == "" then
    -- Packages that ship their license as a file get this placeholder URL from nuget.org
    if entry.licenseFile and entry.licenseFile ~= "" then
      license = "file in the package (" .. entry.licenseFile .. ")"
    elseif
      entry.licenseUrl
      and entry.licenseUrl ~= ""
      and not entry.licenseUrl:find("aka.ms/deprecateLicenseUrl", 1, true)
    then
      license = entry.licenseUrl
    end
  end
  return {
    id = entry.id,
    version = entry.version,
    title = entry.title ~= "" and entry.title or nil,
    description = entry.description,
    authors = authors,
    license = license,
    project_url = entry.projectUrl ~= "" and entry.projectUrl or nil,
    tags = tags or {},
    published = type(entry.published) == "string" and entry.published:sub(1, 10) or nil,
    listed = entry.listed ~= false,
    dependencies = deps,
    deprecation = type(entry.deprecation) == "table" and {
      reasons = entry.deprecation.reasons or {},
      alternative = type(entry.deprecation.alternatePackage) == "table" and entry.deprecation.alternatePackage.id
        or nil,
      message = entry.deprecation.message,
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
  for _, leaf in ipairs(page.items or {}) do
    local entry = leaf.catalogEntry
    if type(entry) == "table" and semver.compare(entry.version, version) == 0 then
      local meta = M.from_catalog(entry)
      if type(leaf.listed) == "boolean" then
        meta.listed = leaf.listed
      end
      return meta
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
      for _, page in ipairs(type(index.items) == "table" and index.items or {}) do
        local holds = type(page) == "table"
          and (not page.lower or semver.compare(page.lower, version) <= 0)
          and (not page.upper or semver.compare(page.upper, version) >= 0)
        if holds and page.items then
          return read(page)
        elseif holds and type(page["@id"]) == "string" then
          return feeds.get_json(feed, page["@id"], function(full, page_err)
            if not full then
              return done(nil, page_err)
            end
            read(full)
          end)
        end
      end
      done(nil, "missing")
    end)
  end)
end

--- Metadata of one version from the package's feed. It is nil when the feed is not known (nothing
--- is asked then), when the feed does not have the version or does not let us see it, and when
--- the request fails: only then `failed` is true. Only an answer is remembered, so after anything
--- else the next call asks again.
---@param id string
---@param version string
---@param cb fun(meta: NugetMetadata?, failed: boolean?)
---@param feed NugetFeed? from `feeds.of`
function M.fetch(id, version, cb, feed)
  if not feed then
    return cb(nil)
  end
  local key = (feed.url .. " " .. id .. "@" .. version):lower()
  if cache[key] ~= nil then
    return cb(cache[key] or nil)
  end
  if waiting[key] then
    table.insert(waiting[key], cb)
    return
  end
  waiting[key] = { cb }
  local function done(meta, err)
    if not err or err == "missing" then
      cache[key] = meta or false
    end
    local cbs = waiting[key] or {}
    waiting[key] = nil
    for _, fn in ipairs(cbs) do
      fn(meta, err == "failed")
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
  cache = {}
end

return M
