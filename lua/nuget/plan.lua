-- Turns "set this package to this version in these projects" into concrete steps, one per
-- place the version is written. Pure: decides, does not run anything.
--
--   project / override / unknown  `dotnet add` in each project (it updates Version or VersionOverride)
--   central                       one `dotnet add`, which rewrites Directory.Packages.props; edited here
--                                 when the version is in a file that one imports (dotnet refuses)
--   imported                      edit the PackageReference in Directory.Build.props (dotnet refuses)
--   imported_central              edit the PackageVersion in Directory.Packages.props
--   global                        edit the GlobalPackageReference in Directory.Packages.props
local solution = require("nuget.solution")

local M = {}

---@class NugetStep
---@field kind "add"|"remove"|"edit"|"delete"|"reference"
---@field id string
---@field version string?
---@field project string? for add / remove
---@field file string? for edit / delete / reference
---@field tag string? item to edit or delete
---@field attr string? "version" | "versionoverride"
---@field label string
---@field shared_with string[]? projects a shared edit also changes

---@param path string
local function short(path)
  return vim.fn.fnamemodify(path, ":t")
end

--- The item that holds a shared version: a PackageVersion is the same one whether the projects
--- reference the package themselves or through Directory.Build.props.
---@type table<string, string>
local TAG = {
  central = "PackageVersion",
  imported_central = "PackageVersion",
  imported = "PackageReference",
  global = "GlobalPackageReference",
}

---@param pkg NugetPackage
---@param matches fun(origin: NugetOrigin): boolean
---@return string[]
local function projects_where(pkg, matches)
  local out = {}
  for path, ref in pairs(pkg.projects) do
    if ref.origin and matches(ref.origin) then
      table.insert(out, path)
    end
  end
  table.sort(out)
  return out
end

--- Projects whose version is the shared one in `file`.
---@param pkg NugetPackage
---@param tag string
---@param file string?
---@return string[]
local function sharing(pkg, tag, file)
  return projects_where(pkg, function(o)
    return TAG[o.kind] == tag and o.file == file
  end)
end

--- Steps that bring `pkg` to `version` in `projects`.
---@param pkg NugetPackage
---@param version string
---@param projects string[]
---@return NugetStep[]
function M.set_version(pkg, version, projects)
  local steps, seen = {}, {}
  for _, path in ipairs(projects) do
    local ref = pkg.projects[path]
    local origin = ref and ref.origin or { kind = "unknown" }
    local kind = origin.kind
    if kind == "project" or kind == "override" or kind == "unknown" then
      table.insert(steps, {
        kind = "add",
        id = pkg.id,
        version = version,
        project = path,
        label = ("Updating %s to %s in %s%s"):format(
          pkg.id,
          version,
          solution.project_name(path),
          kind == "override" and " (VersionOverride)" or ""
        ),
      })
    else
      local key = TAG[kind] .. "\0" .. (origin.file or "")
      if not seen[key] then
        seen[key] = true
        local step = {
          id = pkg.id,
          version = version,
          shared_with = sharing(pkg, TAG[kind], origin.file),
          label = ("Updating %s to %s in %s"):format(pkg.id, version, short(origin.file or "?")),
        }
        if kind == "central" and not origin.edit then
          -- dotnet add on any project using the central version rewrites it for all of them
          step.kind, step.project = "add", path
        else
          step.kind, step.file, step.attr = "edit", origin.file, "version"
          step.tag = TAG[kind]
        end
        table.insert(steps, step)
      end
    end
  end
  return steps
end

--- Steps that install a package in `projects`, at `version` or, with `keep`, at the central version
--- of those that have one. A step that changes a central version says who else uses it.
---@param id string
---@param pkg NugetPackage? as it is now, when some project has it
---@param version string
---@param projects string[]
---@param keep boolean?
---@return NugetStep[]
function M.install(id, pkg, version, projects, keep)
  local steps, edited = {}, {}
  for _, path in ipairs(projects) do
    local ref = pkg and pkg.projects[path]
    local own = ref and ref.origin and (ref.origin.kind == "override" or ref.origin.kind == "project")
    local central = not own and solution.central_version(path, id) or nil
    local name = solution.project_name(path)
    local shared = central and pkg and sharing(pkg, "PackageVersion", central.file) or {}
    -- Written as a property or a range, it may already be this version
    local same = central
      and (
        central.version == version
        or vim.iter(shared):any(function(p)
          return not pkg.projects[p].split and pkg.projects[p].resolved == version
        end)
      )
    local label = ("Installing %s %s in %s"):format(id, central and (keep or same) and central.version or version, name)
    if central and central.edit then
      -- dotnet refuses to add a package whose central version is in an imported file
      if not keep and not same and not edited[central.file] then
        table.insert(steps, {
          kind = "edit",
          id = id,
          version = version,
          file = central.file,
          tag = "PackageVersion",
          attr = "version",
          shared_with = shared,
          label = ("Updating %s to %s in %s"):format(id, version, short(central.file)),
        })
        edited[central.file] = true
      end
      table.insert(steps, { kind = "reference", id = id, file = path, label = label })
    elseif central and (keep or same) then
      -- Without a version dotnet leaves the central one as it is
      table.insert(steps, { kind = "add", id = id, project = path, label = label })
    else
      table.insert(steps, {
        kind = "add",
        id = id,
        version = version,
        project = path,
        shared_with = central and shared or nil,
        label = label,
      })
    end
  end
  return steps
end

--- Steps that remove `pkg` from `projects`. Items in shared files can only go for everyone.
---@param pkg NugetPackage
---@param projects string[]
---@return NugetStep[]
function M.remove(pkg, projects)
  local steps, seen = {}, {}
  for _, path in ipairs(projects) do
    local ref = pkg.projects[path]
    local origin = ref and ref.origin or { kind = "unknown" }
    local kind = origin.kind
    if kind == "imported" or kind == "imported_central" or kind == "global" then
      local key = origin.ref_file or ""
      if not seen[key] then
        seen[key] = true
        table.insert(steps, {
          kind = "delete",
          id = pkg.id,
          file = origin.ref_file,
          tag = kind == "global" and "GlobalPackageReference" or "PackageReference",
          -- Those that get the reference from there, wherever their version is
          shared_with = projects_where(pkg, function(o)
            return o.ref_file == origin.ref_file
          end),
          label = ("Removing %s from %s"):format(pkg.id, short(origin.ref_file or "?")),
        })
      end
    else
      table.insert(steps, {
        kind = "remove",
        id = pkg.id,
        project = path,
        label = ("Removing %s from %s"):format(pkg.id, solution.project_name(path)),
      })
    end
  end
  return steps
end

--- Whether any step edits a file directly, which needs a restore afterwards.
---@param steps NugetStep[]
---@return boolean
function M.needs_restore(steps)
  return vim.iter(steps):any(function(s)
    return s.kind == "edit" or s.kind == "delete" or s.kind == "reference"
  end)
end

--- Projects a step changes besides the ones that were picked, for a confirmation.
---@param steps NugetStep[]
---@param picked string[]
---@return string[]
function M.also_affected(steps, picked)
  local set = {}
  for _, p in ipairs(picked) do
    set[p] = true
  end
  local out = {}
  for _, step in ipairs(steps) do
    for _, p in ipairs(step.shared_with or {}) do
      if not set[p] then
        set[p] = true
        table.insert(out, p)
      end
    end
  end
  table.sort(out)
  return out
end

return M
