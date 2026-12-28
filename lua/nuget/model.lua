-- Merges the `dotnet list package` reports into one view per package.
local semver = require("nuget.semver")
local solution = require("nuget.solution")

local M = {}

---@class NugetVulnerability
---@field severity string Low|Moderate|High|Critical
---@field url string

--- What some frameworks of a project reference.
---@class NugetFrameworkRef
---@field requested string? as written in the project or Directory.Packages.props
---@field resolved string?
---@field frameworks string[]

--- With a version per target framework, `requested` and `resolved` are those of the lowest one, which
--- an update is judged from, and `split` has them all, lowest first.
---@class NugetProjectRef: NugetFrameworkRef
---@field split NugetFrameworkRef[]?
---@field origin NugetOrigin? where the version is written

---@class NugetPackage
---@field id string
---@field projects table<string, NugetProjectRef> direct references, by project path
---@field transitive table<string, string> transitive only: project path -> resolved version, the
--- lowest when the frameworks differ
---@field transitive_versions table<string, table<string, true>> every version resolved, by project
---@field latest string? from the outdated report
---@field latest_hint boolean? the latest version came from a quick check
---@field available string[]? every version a feed lists: its flat container (unlisted ones
--- included) from the quick checks, or `dotnet package search` when `U` needed them
---@field vulnerabilities NugetVulnerability[]
---@field vulnerable_in table<string, true> projects whose resolved version is vulnerable
---@field vulnerable_versions table<string, true>
---@field deprecation {reasons: string[], alternative: string?}?
---@field central string? the shared file (Directory.Packages.props / Directory.Build.props) holding its version

---@class NugetModel
---@field packages table<string, NugetPackage> by lower-case id
---@field projects string[] every project of the target, sorted by name
---@field loaded table<NugetListKind, boolean>
---@field outdated_has_problems boolean? the outdated report could not reach every feed
---@field unchecked integer packages whose feed gave the quick checks no answer about newer versions

local SEVERITY_RANK = { low = 1, moderate = 2, high = 3, critical = 4 }

---@return NugetModel
function M.new()
  return { packages = {}, projects = {}, loaded = {}, unchecked = 0 }
end

---@param model NugetModel
---@param id string
---@return NugetPackage
local function package(model, id)
  local key = id:lower()
  local pkg = model.packages[key]
  if not pkg then
    pkg = {
      id = id,
      projects = {},
      transitive = {},
      transitive_versions = {},
      vulnerabilities = {},
      vulnerable_in = {},
      vulnerable_versions = {},
    }
    model.packages[key] = pkg
  end
  return pkg
end

--- Iterate (project path, framework, package entry, is_transitive) over a report.
local function each_entry(report, fn)
  for _, project in ipairs(report.projects or {}) do
    for _, fw in ipairs(project.frameworks or {}) do
      for _, entry in ipairs(fw.topLevelPackages or {}) do
        fn(project.path, fw.framework, entry, false)
      end
      for _, entry in ipairs(fw.transitivePackages or {}) do
        fn(project.path, fw.framework, entry, true)
      end
    end
  end
end

--- The version a reference is at: as written, or the resolved one for a range or a floating version.
---@param ref NugetFrameworkRef
---@return string?
function M.version_of(ref)
  return semver.effective(ref.requested, ref.resolved)
end

--- What a project references, one per distinct version, lowest first: more than one only with a
--- version per target framework.
---@param ref NugetProjectRef
---@return NugetFrameworkRef[]
function M.parts(ref)
  return ref.split or { ref }
end

--- Why an update has to ask before it replaces what a project references: "range" when it is
--- pinned (`[12.0.1]`), a range or a floating version, "frameworks" with a version per target
--- framework. Nil for a plain version.
---@param ref NugetProjectRef
---@return "range"|"frameworks"|nil
function M.held(ref)
  if ref.split then
    return "frameworks"
  end
  return ref.requested and ref.requested:find("[%[%(%*]") and not ref.requested:find("$(", 1, true) and "range" or nil
end

--- Add what one framework references to the parts of a project.
---@param parts NugetFrameworkRef[]
---@param entry table package entry of a report
---@param framework string
local function add_part(parts, entry, framework)
  for _, part in ipairs(parts) do
    if part.requested == entry.requestedVersion and part.resolved == entry.resolvedVersion then
      table.insert(part.frameworks, framework)
      return
    end
  end
  table.insert(parts, {
    requested = entry.requestedVersion,
    resolved = entry.resolvedVersion,
    frameworks = { framework },
  })
end

--- Fold one report into the model.
---@param model NugetModel
---@param kind NugetListKind
---@param report {projects: table[], problems: string[]?}
function M.apply(model, kind, report)
  model.loaded[kind] = true
  if kind == "outdated" then
    model.outdated_has_problems = #(report.problems or {}) > 0
  end

  -- Reports arrive in any order; a refresh starts from a new model instead of resetting here
  if kind == "plain" or kind == "transitive" then
    local seen = {}
    model.projects = {}
    for _, project in ipairs(report.projects or {}) do
      if project.path and not seen[project.path] then
        seen[project.path] = true
        table.insert(model.projects, project.path)
      end
    end
    solution.sort_by_name(model.projects)
  end

  ---@type table<NugetProjectRef, NugetFrameworkRef[]>
  local parts_of = {}

  each_entry(report, function(path, framework, entry, transitive)
    if not entry.id then
      return
    end
    local pkg = package(model, entry.id)
    if transitive then
      local version = entry.resolvedVersion
      if version then
        local versions = pkg.transitive_versions[path] or {}
        versions[version] = true
        pkg.transitive_versions[path] = versions
      end
      local lowest = pkg.transitive[path]
      if not pkg.projects[path] and version and (not lowest or semver.compare(version, lowest) < 0) then
        pkg.transitive[path] = version
      end
    elseif kind == "plain" or kind == "transitive" then
      local ref = pkg.projects[path] or { frameworks = {} }
      parts_of[ref] = parts_of[ref] or {}
      add_part(parts_of[ref], entry, framework)
      if not vim.tbl_contains(ref.frameworks, framework) then
        table.insert(ref.frameworks, framework)
      end
      pkg.projects[path] = ref
      pkg.transitive[path] = nil
    end

    if kind == "outdated" and not transitive and semver.parse(entry.latestVersion) then
      if pkg.latest_hint or not pkg.latest or semver.compare(entry.latestVersion, pkg.latest) > 0 then
        pkg.latest, pkg.latest_hint = entry.latestVersion, nil
      end
    elseif kind == "vulnerable" and entry.vulnerabilities then
      pkg.vulnerable_in[path] = true
      if entry.resolvedVersion then
        pkg.vulnerable_versions[entry.resolvedVersion] = true
      end
      for _, v in ipairs(entry.vulnerabilities) do
        local known = vim.iter(pkg.vulnerabilities):any(function(x)
          return x.url == v.advisoryurl
        end)
        if not known then
          table.insert(pkg.vulnerabilities, { severity = v.severity or "Unknown", url = v.advisoryurl })
        end
      end
    elseif kind == "deprecated" and entry.deprecationReasons then
      pkg.deprecation = {
        reasons = entry.deprecationReasons,
        alternative = entry.alternativePackage and entry.alternativePackage.id,
      }
    end
  end)

  for ref, parts in pairs(parts_of) do
    table.sort(parts, function(a, b)
      return semver.compare(M.version_of(a) or "0", M.version_of(b) or "0") < 0
    end)
    ref.requested, ref.resolved = parts[1].requested, parts[1].resolved
    ref.split = #parts > 1 and parts or nil
  end

  -- A complete report supersedes quick checks, which can include unlisted versions.
  if kind == "outdated" and not model.outdated_has_problems then
    for _, pkg in pairs(model.packages) do
      if pkg.latest_hint then
        pkg.latest, pkg.latest_hint = nil, nil
      end
    end
  end

  if kind == "plain" or kind == "transitive" then
    for _, pkg in pairs(model.packages) do
      -- Where each project's version is written decides how to change it
      local shared
      for path, ref in pairs(pkg.projects) do
        ref.origin = solution.version_origin(path, pkg.id)
        if ref.origin.kind ~= "project" and ref.origin.kind ~= "override" and ref.origin.kind ~= "unknown" then
          shared = shared or ref.origin.file
        end
      end
      -- The file to point at when the version is not in the projects themselves
      pkg.central = shared
    end
  end
end

--- A latest version learned from the package's feed before the outdated report; the report replaces it.
--- The versions the feed lists are kept either way: the outdated report names only the latest
--- one, and an update kept within a limit needs the others.
---@param model NugetModel
---@param id string
---@param latest string?
---@param versions string[]?
function M.hint_latest(model, id, latest, versions)
  local pkg = model.packages[id:lower()]
  if not pkg then
    return
  end
  pkg.available = versions or pkg.available
  if not latest or (model.loaded.outdated and not model.outdated_has_problems) then
    return
  end
  if pkg.latest and not pkg.latest_hint then
    return
  end
  pkg.latest, pkg.latest_hint = latest, true
end

--- Advisories found for the version a project resolves. Merged with what the vulnerable report
--- says, so it does not matter which arrives first.
---@param model NugetModel
---@param id string
---@param project string
---@param advisories {severity: string, url: string}[]
---@param version string? the one they are about
function M.add_vulnerabilities(model, id, project, advisories, version)
  if #advisories == 0 then
    return
  end
  local pkg = model.packages[id:lower()]
  if not pkg then
    return
  end
  pkg.vulnerable_in[project] = true
  if version then
    pkg.vulnerable_versions[version] = true
  end
  for _, a in ipairs(advisories) do
    local known = vim.iter(pkg.vulnerabilities):any(function(x)
      return x.url == a.url
    end)
    if not known then
      table.insert(pkg.vulnerabilities, { severity = a.severity, url = a.url })
    end
  end
end

---@param model NugetModel
---@param id string
---@param deprecation {reasons: string[], alternative: string?}
function M.set_deprecation(model, id, deprecation)
  local pkg = model.packages[id:lower()]
  if pkg and not pkg.deprecation then
    pkg.deprecation = { reasons = deprecation.reasons, alternative = deprecation.alternative }
  end
end

--- Every (project, version) a package resolves to, direct and transitive.
---@param pkg NugetPackage
---@return {project: string, version: string}[]
function M.resolutions(pkg)
  local out = {}
  for path, ref in pairs(pkg.projects) do
    for _, part in ipairs(M.parts(ref)) do
      local v = part.resolved or M.version_of(part)
      if v then
        table.insert(out, { project = path, version = v })
      end
    end
  end
  -- Also of a project that references the package itself only for some of its frameworks
  for path, versions in pairs(pkg.transitive_versions) do
    for v in pairs(versions) do
      table.insert(out, { project = path, version = v })
    end
  end
  return out
end

--- Versions a package is referenced at, one per distinct version, highest first.
---@param pkg NugetPackage
---@return string[]
function M.versions(pkg)
  local seen, list = {}, {}
  for _, ref in pairs(pkg.projects) do
    for _, part in ipairs(M.parts(ref)) do
      local v = M.version_of(part)
      if v and not seen[v] then
        seen[v] = true
        table.insert(list, v)
      end
    end
  end
  return semver.sort_desc(list)
end

--- Projects referencing the package directly, sorted by name.
---@param pkg NugetPackage
---@return string[]
function M.project_paths(pkg)
  return solution.sort_by_name(vim.tbl_keys(pkg.projects))
end

---@param pkg NugetPackage
---@return boolean
function M.is_direct(pkg)
  return next(pkg.projects) ~= nil
end

--- Whether every framework of the project is at `version`.
---@param ref NugetProjectRef
---@param version string
---@return boolean
function M.is_at(ref, version)
  return vim.iter(M.parts(ref)):all(function(part)
    return M.version_of(part) == version
  end)
end

--- What a project references, as text: `12.0.1`, or `12.0.1 net6.0, 13.0.4 net8.0`.
---@param ref NugetProjectRef
---@param written boolean? as written, a range included, instead of the version it is at
---@return string
function M.describe(ref, written)
  return table.concat(
    vim.tbl_map(function(part)
      local version = written and part.requested or M.version_of(part) or "?"
      return ref.split and (version .. " " .. table.concat(part.frameworks, " ")) or version
    end, M.parts(ref)),
    ", "
  )
end

---@param ref NugetProjectRef
---@param version string
---@return boolean
local function is_below(ref, version)
  local current = M.version_of(ref)
  return not current or semver.compare(current, version) < 0
end

--- Projects whose version, or that of one of their frameworks, is below `version`.
---@param pkg NugetPackage
---@param version string
---@return string[]
function M.projects_below(pkg, version)
  local out = {}
  for path, ref in pairs(pkg.projects) do
    if is_below(ref, version) then
      table.insert(out, path)
    end
  end
  return solution.sort_by_name(out)
end

---@param pkg NugetPackage
---@return boolean
function M.has_update(pkg)
  if pkg.latest then
    for _, ref in pairs(pkg.projects) do
      if is_below(ref, pkg.latest) then
        return true
      end
    end
  end
  return false
end

--- The version a project references, when it can be compared: nil for a `$(Property)` or a
--- range that did not resolve.
---@param ref NugetProjectRef
---@return string?
local function readable_version(ref)
  local v = semver.effective(ref.requested, ref.resolved)
  return v and semver.parse(v) and v or nil
end

--- The version an update starts from: the lowest one among the projects it would change, so
--- that projects at different versions are judged by the biggest jump. Projects whose version
--- cannot be read are left out; nil without an update or when none can be read.
---@param pkg NugetPackage
---@return string?
function M.update_base(pkg)
  if not pkg.latest then
    return nil
  end
  local base
  for _, ref in pairs(pkg.projects) do
    local v = is_below(ref, pkg.latest) and readable_version(ref)
    if v and (not base or semver.compare(v, base) < 0) then
      base = v
    end
  end
  return base
end

--- What kind of update the latest version is: patch, minor or major. Nil without an update, or
--- when no project's version can be read.
---@param pkg NugetPackage
---@return NugetBump?
function M.bump(pkg)
  local base = M.update_base(pkg)
  return base and semver.bump(base, pkg.latest) or nil
end

---@class NugetUpdateGroup
---@field version string what these projects go to
---@field bump NugetBump? the biggest jump among the projects whose version can be read
---@field unreadable boolean? some of them are at a version that cannot be read
---@field projects string[]

---@alias NugetUpdateMissing "versions"|"unreadable"|"held"

--- How an update kept within `max_bump` changes `pkg`, decided project by project from the
--- version each one is at: to the latest version when that is within the limit, otherwise to the
--- highest the limit allows from there. Projects are grouped by the version they go to; one with
--- no version within the limit is left as it is.
---
--- A project whose version cannot be read goes to the latest version when there is no limit, and
--- is left out under one. Nothing is planned when the answer is unknown, and the second value
--- says why: "versions" when they were never listed (a feed that cannot be asked directly),
--- "unreadable" when no project's version can be read under a limit, "held" when no project is left
--- after leaving out those whose version is there on purpose (see `held`), the third value.
---@param pkg NugetPackage
---@param max_bump NugetBump
---@param include_prerelease boolean?
---@return NugetUpdateGroup[], NugetUpdateMissing?, string[] held
function M.update_plan(pkg, max_bump, include_prerelease)
  -- A shared version is held for every project using it, whichever of them shows why
  local held_files = {}
  for _, ref in pairs(pkg.projects) do
    if M.held(ref) and ref.origin and solution.is_shared(ref.origin) and ref.origin.file then
      held_files[ref.origin.file] = true
    end
  end
  local held, below = {}, {}
  for _, path in ipairs(pkg.latest and M.projects_below(pkg, pkg.latest) or {}) do
    local ref = pkg.projects[path]
    local shared = ref.origin and solution.is_shared(ref.origin) and held_files[ref.origin.file]
    table.insert((M.held(ref) or shared) and held or below, path)
  end
  if #below == 0 then
    return {}, #held > 0 and "held" or nil, held
  end
  local groups, by_version = {}, {}
  local function add(version, bump, path)
    local g = by_version[version]
    if not g then
      g = { version = version, projects = {} }
      by_version[version] = g
      table.insert(groups, g)
    end
    if not bump then
      g.unreadable = true
    elseif not g.bump or not semver.within(bump, g.bump) then
      g.bump = bump
    end
    table.insert(g.projects, path)
  end
  -- Many projects are at the same few versions
  ---@type table<string, string|false>
  local targets = {}
  local readable, unreadable = 0, {}
  for _, path in ipairs(below) do
    local v = readable_version(pkg.projects[path])
    local bump = v and semver.bump(v, pkg.latest)
    if not bump then
      table.insert(unreadable, path)
    else
      readable = readable + 1
      if semver.within(bump, max_bump) then
        add(pkg.latest, bump, path)
      elseif not pkg.available then
        return {}, "versions", held
      else
        if targets[v] == nil then
          targets[v] = semver.highest_within(pkg.available, v, max_bump, include_prerelease) or false
        end
        local target = targets[v]
        if target then
          add(target, semver.bump(v, target), path)
        end
      end
    end
  end
  if max_bump == "major" then
    for _, path in ipairs(unreadable) do
      add(pkg.latest, nil, path)
    end
  elseif readable == 0 then
    return {}, "unreadable", held
  end
  table.sort(groups, function(a, b)
    return semver.compare(a.version, b.version) < 0
  end)
  return groups, nil, held
end

--- The biggest jump of a plan: what it is labelled with. Nil when it is empty, or "major" when
--- it moves a project whose version cannot be read, judged as the biggest jump there can be.
---@param groups NugetUpdateGroup[]
---@return NugetBump?
function M.plan_bump(groups)
  local biggest
  for _, g in ipairs(groups) do
    local bump = g.unreadable and "major" or g.bump
    if not biggest or not semver.within(bump, biggest) then
      biggest = bump
    end
  end
  return biggest
end

--- For a package whose latest version is a major update, the highest update that stays on the
--- same major as the lowest project it would change: the safe choice offered next to it. Nil
--- otherwise, or when the versions were never listed.
---@param pkg NugetPackage
---@param include_prerelease boolean?
---@return string?
function M.safe_update(pkg, include_prerelease)
  if M.bump(pkg) ~= "major" or not pkg.available then
    return nil
  end
  local safe = semver.highest_within(pkg.available, M.update_base(pkg), "minor", include_prerelease)
  -- All the frameworks of a project change together: not a safe choice for one already above it
  for _, ref in pairs(safe and pkg.projects or {}) do
    local parts = M.parts(ref)
    local lowest, highest = M.version_of(parts[1]), M.version_of(parts[#parts])
    if ref.split and semver.compare(lowest or "0", safe) < 0 and semver.compare(highest or "0", safe) > 0 then
      return nil
    end
  end
  return safe
end

---@param pkg NugetPackage
---@return boolean
function M.is_inconsistent(pkg)
  return #M.versions(pkg) > 1
end

--- Highest severity among the advisories, as a rank (0 when not vulnerable).
---@param pkg NugetPackage
---@return integer, string?
function M.severity(pkg)
  local rank, name = 0, nil
  for _, v in ipairs(pkg.vulnerabilities) do
    local r = SEVERITY_RANK[(v.severity or ""):lower()] or 1
    if r > rank then
      rank, name = r, v.severity
    end
  end
  return rank, name
end

---@param model NugetModel
---@param filter fun(pkg: NugetPackage): boolean
---@return NugetPackage[]
local function select(model, filter)
  local out = {}
  for _, pkg in pairs(model.packages) do
    if filter(pkg) then
      table.insert(out, pkg)
    end
  end
  table.sort(out, function(a, b)
    return a.id:lower() < b.id:lower()
  end)
  return out
end

--- Packages referenced directly by at least one project.
function M.installed(model)
  return select(model, M.is_direct)
end

--- Packages that only come in transitively but are vulnerable: the fix is a direct reference.
function M.transitive_vulnerable(model)
  return select(model, function(pkg)
    return not M.is_direct(pkg) and #pkg.vulnerabilities > 0
  end)
end

--- Direct packages with a newer version, vulnerable ones first.
function M.updates(model)
  local list = select(model, function(pkg)
    return M.is_direct(pkg) and M.has_update(pkg)
  end)
  table.sort(list, function(a, b)
    local ra, rb = M.severity(a), M.severity(b)
    if ra ~= rb then
      return ra > rb
    end
    return a.id:lower() < b.id:lower()
  end)
  return list
end

--- Direct packages referenced at different versions across projects.
function M.inconsistent(model)
  return select(model, function(pkg)
    return M.is_direct(pkg) and M.is_inconsistent(pkg)
  end)
end

return M
