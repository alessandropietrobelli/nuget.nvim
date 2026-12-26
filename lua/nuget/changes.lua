-- What changed between the installed version of a package and the latest one: a link to its
-- release notes, and a GitHub comparison between the two tags.
--
-- The nuspec is read rather than the catalog entry registry.lua uses, which rarely has the
-- repository. Tags come from `git ls-remote`, which does not count against the rate limit of
-- GitHub's API.
local feeds = require("nuget.feeds")
local registry = require("nuget.registry")
local semver = require("nuget.semver")

local M = {}

---@class NugetChanges
---@field notes_url string?
---@field compare_url string? only when both versions have a tag

---@type table<string, NugetChanges>
local cache = {}
---@type table<string, fun(changes: NugetChanges?, failed: boolean?)[]>
local waiting = {}
---@type table<string, string[]> tags by repository URL
local tags_cache = {}

-- Repositories whose bare tags are numbered apart from their packages: the tag 3.7.404.0 of the
-- AWS SDK is two years older than AWSSDK.S3 3.7.404
local OWN_NUMBERING = { ["https://github.com/aws/aws-sdk-net"] = true }

local ENTITIES = { lt = "<", gt = ">", quot = '"', apos = "'", amp = "&" }

---@param s string
---@return string
local function unescape(s)
  s = s:gsub("^%s*<!%[CDATA%[(.-)%]%]>%s*$", "%1")
  return vim.trim((s:gsub("&(%a+);", ENTITIES)))
end

--- The https URL of a GitHub repository, from a URL with a scheme or `git@github.com:owner/repo`;
--- nil for anything else.
---@param url string?
---@return string?
function M.github_repo(url)
  if not url then
    return nil
  end
  local host, path = url:match("^%a[%w+]*://([^/]+)/(.+)$")
  if not host then
    host, path = url:match("^([^/:]+):(.+)$") -- git@github.com:owner/repo.git
  end
  host = host and host:gsub("^[^@]*@", ""):gsub("^www%.", ""):lower()
  local owner, repo = (path or ""):match("^([%w%-]+)/([%w%-_%.]+)")
  if host ~= "github.com" or not owner then
    return nil
  end
  return ("https://github.com/%s/%s"):format(owner, (repo:gsub("%.git$", "")))
end

--- The parts of a nuspec that lead to the changes.
---@param text string
---@return {notes: string?, repository: string?}
function M.parse_nuspec(text)
  local notes = text:match("<releaseNotes>(.-)</releaseNotes>")
  notes = notes and unescape(notes)
  local repository = text:match("<repository%s([^>]*)>")
  repository = repository and (" " .. repository):match("%surl%s*=%s*[\"']([^\"']+)[\"']")
  local project = text:match("<projectUrl>(.-)</projectUrl>")
  return {
    notes = notes ~= "" and notes or nil,
    -- Packages without a repository often have it as their project site
    repository = M.github_repo(repository and unescape(repository)) or M.github_repo(project and unescape(project)),
  }
end

-- Pages about one change, which a one-line note mentions rather than points to
local ONE_CHANGE = { "issues", "pull", "commit", "discussions" }

--- The link in release notes that are a single line with exactly one URL ("See https://… for
--- details"), unless it is to an issue, a pull request or the like. Notes with several lines or
--- links are prose, and a link in them may be about anything.
---@param notes string?
---@return string?
local function only_link(notes)
  if not notes or notes:find("\n", 1, true) then
    return nil
  end
  local found
  for url in notes:gmatch("https?://[^%s<>\"']+") do
    if found then
      return nil
    end
    found = url:gsub("[%.,;:!%)%]]+$", "")
  end
  for _, page in ipairs(ONE_CHANGE) do
    if found and found:find("github%.com/[^/]+/[^/]+/" .. page .. "/") then
      return nil
    end
  end
  return found
end

--- The tag of a version: "1.2.3" or "v1.2.3", after "release" or, in repositories with several
--- packages, the package id. The one with the id wins, since the others may be another package's,
--- then the bare version. Compared as versions: "1.2" is the tag of 1.2.0. A fourth number the
--- version does not have is a numbering of the repository's own, not the package's.
---@param tags string[]
---@param id string
---@param version string
---@param with_id boolean? only accept a tag with the package id
---@return string?
function M.find_tag(tags, id, version, with_id)
  local four = version:match("^%d+%.%d+%.%d+%.%d+") ~= nil
  local best, best_rank
  for _, tag in ipairs(tags) do
    local prefix, number = tag:match("^(.-)[vV]?(%d+%.%d.*)$")
    local name = prefix and prefix:lower():gsub("[%-_/@%.]+$", "")
    local rank = name == id:lower() and 1 or name == "" and 2 or name == "release" and 3 or nil
    if rank and rank > 1 and (with_id or (not four and number:match("^%d+%.%d+%.%d+%.%d+"))) then
      rank = nil
    end
    if rank and (not best_rank or rank < best_rank) and semver.compare(number, version) == 0 then
      best, best_rank = tag, rank
    end
  end
  return best
end

---@param tag string
---@return string
local function encode(tag)
  return (tag:gsub("[^%w%-%._~/]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

--- Tags of a repository; nil when they could not be read.
---@param repo string
---@param cb fun(tags: string[]?)
local function fetch_tags(repo, cb)
  if tags_cache[repo] then
    return cb(tags_cache[repo])
  end
  -- Never ask for credentials: a repository that wants them has no public comparison
  local cmd = { "git", "-c", "credential.helper=", "ls-remote", "--tags", "--refs", repo }
  local env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "true", SSH_ASKPASS = "true" }
  local ok = pcall(vim.system, cmd, { text = true, timeout = 15000, env = env }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        return cb(nil)
      end
      local tags = {}
      for tag in (result.stdout or ""):gmatch("refs/tags/([^\r\n]+)") do
        table.insert(tags, tag)
      end
      tags_cache[repo] = tags
      cb(tags)
    end)
  end)
  if not ok then
    cb(nil)
  end
end

local function key_of(id, from, to, feed)
  return feeds.key(feed) .. ("%s@%s...%s"):format(id, from or "", to):lower()
end

--- The answer `fetch` already has, if any.
---@param id string
---@param from string?
---@param to string
---@param feed NugetFeed?
---@return NugetChanges?
function M.cached(id, from, to, feed)
  return feed and cache[key_of(id, from, to, feed)] or nil
end

--- Links to what changed in `id` from one version to another. `failed` says something could not
--- be reached: what was found is still given, and the next call asks again. `why` says that
--- nothing was looked up, because the feed is not known or does not let us in.
---@param id string
---@param from string? nil when the installed version cannot be read: then nothing is compared
---@param to string
---@param cb fun(changes: NugetChanges?, failed: boolean?, why: "unknown"|"denied"|nil)
---@param feed NugetFeed? the package's, from `feeds.of`; without it nothing is asked
function M.fetch(id, from, to, cb, feed)
  if not feed then
    return cb(nil, false, "unknown")
  end
  local key = key_of(id, from, to, feed)
  if cache[key] then
    return cb(cache[key])
  end
  if waiting[key] then
    table.insert(waiting[key], cb)
    return
  end
  waiting[key] = { cb }
  -- A refresh meanwhile starts new tables: this answer stays with the old ones
  local store, queue = cache, waiting
  local function done(changes, failed, why)
    if not failed and not why then
      store[key] = changes
    end
    local cbs = queue[key] or {}
    queue[key] = nil
    for _, fn in ipairs(cbs) do
      fn(changes, failed, why)
    end
  end

  local name, version = id:lower(), to:gsub("%+.*$", ""):lower()
  local function read(text, err)
    if not text then
      return done(err == "missing" and {} or nil, err == "failed", err == "denied" and "denied" or nil)
    elseif not text:find("<package[%s>]") then
      -- A proxy or a login page answering for the feed
      return done(nil, true)
    end
    local nuspec = M.parse_nuspec(text)
    local repo = nuspec.repository
    -- Only nuget.org has a page to read the notes on
    local gallery = nuspec.notes and feed.nuget_org and registry.gallery_url(id, version)
    local changes = {
      notes_url = only_link(nuspec.notes)
        or (repo and repo .. "/releases")
        or (gallery and gallery .. "#releasenotes-body-tab")
        or nil,
    }
    if not repo or not from then
      return done(changes)
    end
    fetch_tags(repo, function(tags)
      local with_id = OWN_NUMBERING[repo:lower()]
      local old = tags and M.find_tag(tags, id, from, with_id)
      local new = tags and M.find_tag(tags, id, to, with_id)
      if old and new then
        changes.compare_url = ("%s/compare/%s...%s"):format(repo, encode(old), encode(new))
      end
      done(changes, tags == nil)
    end)
  end
  feeds.resource(feed, "packages", function(base, err)
    if not base then
      return read(nil, err)
    end
    feeds.get(feed, ("%s%s/%s/%s.nuspec"):format(base, name, version, name), read)
  end)
end

function M.clear_cache()
  cache, waiting, tags_cache = {}, {}, {}
end

return M
