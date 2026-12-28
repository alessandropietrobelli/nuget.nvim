-- Finds what to manage: a solution, or the projects of a folder without one.
local M = {}

---@class NugetTarget
---@field kind "solution"|"projects"
---@field path string solution file, or the folder holding the projects
---@field name string
---@field projects string[]? project files, for kind = "projects"

--- The solution files of a folder. Read as a list of names, not with a glob: characters such as
--- `,`, `[` and `{` in the path would mean something else there.
---@param dir string
---@return string[]
local function solutions_in(dir)
  local found = {}
  for name, kind in vim.fs.dir(dir) do
    if kind ~= "directory" and name:match("^[^.].*%.slnx?$") then
      table.insert(found, vim.fs.joinpath(dir, name))
    end
  end
  table.sort(found)
  return found
end

--- Solutions in `dir`, or in the closest parent that has one.
---@param dir string
---@return string[]
function M.find_solutions(dir)
  local current = vim.fs.normalize(dir)
  while current do
    local found = solutions_in(current)
    if #found > 0 then
      return found
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end
  return {}
end

--- Project files under `dir`, skipping build output.
---@param dir string
---@return string[]
function M.find_projects(dir)
  local found = {}
  for _, ext in ipairs({ "csproj", "fsproj", "vbproj" }) do
    for _, path in
      ipairs(vim.fs.find(function(name)
        return name:match("%." .. ext .. "$") ~= nil
      end, { path = dir, type = "file", limit = math.huge }))
    do
      if not path:match("/bin/") and not path:match("/obj/") then
        table.insert(found, path)
      end
    end
  end
  table.sort(found)
  return found
end

--- Resolve the target to manage. `explicit` is a solution or project path from the config;
--- otherwise the solution next to `dir` (asking when there are several), or its projects.
---@param dir string
---@param explicit string?
---@param cb fun(target: NugetTarget?)
function M.resolve(dir, explicit, cb)
  if explicit and explicit ~= "" then
    local path = vim.fs.normalize(vim.fn.fnamemodify(explicit, ":p"))
    if path:match("%.slnx?$") then
      return cb({ kind = "solution", path = path, name = vim.fn.fnamemodify(path, ":t") })
    end
    return cb({
      kind = "projects",
      path = vim.fs.dirname(path),
      name = vim.fn.fnamemodify(path, ":t"),
      projects = { path },
    })
  end

  local solutions = M.find_solutions(dir)
  if #solutions == 1 then
    return cb({ kind = "solution", path = solutions[1], name = vim.fn.fnamemodify(solutions[1], ":t") })
  elseif #solutions > 1 then
    vim.ui.select(solutions, {
      prompt = "NuGet: solution",
      format_item = function(item)
        return vim.fn.fnamemodify(item, ":~:.")
      end,
    }, function(choice)
      cb(choice and { kind = "solution", path = choice, name = vim.fn.fnamemodify(choice, ":t") } or nil)
    end)
    return
  end

  local projects = M.find_projects(dir)
  if #projects == 0 then
    return cb(nil)
  end
  cb({ kind = "projects", path = dir, name = vim.fn.fnamemodify(dir, ":t"), projects = projects })
end

---@type table<string, string>
local names = {}

--- Short display name of a project file.
---@param path string
---@return string
function M.project_name(path)
  local name = names[path]
  if not name then
    name = vim.fn.fnamemodify(path, ":t"):gsub("%.%w+proj$", "")
    names[path] = name
  end
  return name
end

--- Sort project files by display name.
---@param paths string[]
---@return string[] the same list
function M.sort_by_name(paths)
  table.sort(paths, function(a, b)
    local x, y = M.project_name(a):lower(), M.project_name(b):lower()
    if x ~= y then
      return x < y
    end
    return a < b
  end)
  return paths
end

---@type table<string, string|false>
local text_cache = {}
--- By project: the Directory.Packages.props files that manage it, false when none does.
---@type table<string, string[]|false>
local cpm_cache = {}

---@param path string
---@return string?
local function read(path)
  if text_cache[path] == nil then
    text_cache[path] = require("nuget.xml").read(path) or false
  end
  return text_cache[path] or nil
end

--- By tag, file and lower-case package id: the items naming the package.
---@type table<string, table<string, table<string, NugetXmlItem[]>>>
local items_cache = {}

--- The items of a file that name a package. The file is read through once for all its packages.
---@param path string
---@param tag string
---@param id string
---@return NugetXmlItem[]
local function items_of(path, tag, id)
  local by_file = items_cache[tag] or {}
  items_cache[tag] = by_file
  local by_id = by_file[path]
  if not by_id then
    by_id = {}
    for _, item in ipairs(require("nuget.xml").items(read(path) or "", { tag })) do
      local include = item.attrs.include or item.attrs.update
      for part in (include and include.value or ""):gmatch("[^;]+") do
        local key = vim.trim(part):lower()
        by_id[key] = by_id[key] or {}
        table.insert(by_id[key], item)
      end
    end
    by_file[path] = by_id
  end
  return by_id[id:lower()] or {}
end

---@type table<string, string|false>
local above_cache = {}

---@param name string
---@param dir string
---@return string?
local function find_above(name, dir)
  local key = name .. "\0" .. dir
  if above_cache[key] == nil then
    above_cache[key] = vim.fs.find(name, { path = dir, upward = true, type = "file" })[1] or false
  end
  return above_cache[key] or nil
end

--- The file an `<Import Project="…">` names, when it can be told without MSBuild: the one of that
--- name in a folder above (`GetPathOfFileAbove`), or a path relative to the importing file.
---@param project string the attribute
---@param from string the importing file
---@return string?
local function imported_file(project, from)
  local dir = vim.fs.dirname(from)
  local above = project:match("GetPathOfFileAbove%(%s*['\"]?([%w%._%-]+)")
  if above then
    local parent = vim.fs.dirname(dir)
    return parent ~= dir and find_above(above, parent) or nil
  end
  local path = project:gsub("%$%(MSBuildThisFileDirectory%)", ""):gsub("\\", "/")
  if path == "" or path:find("[$*]") then
    return nil
  end
  local absolute = path:match("^/") or path:match("^%a:/")
  path = vim.fs.normalize(absolute and path or (dir .. "/" .. path))
  return read(path) and path or nil
end

--- A file and those it imports, directly or not, nearest first.
---@param file string?
---@return string[]
local function with_imports(file)
  local files, seen = {}, {}
  local function visit(path)
    if seen[path] then
      return
    end
    seen[path] = true
    table.insert(files, path)
    for _, project in ipairs(require("nuget.xml").imports(read(path) or "")) do
      local imported = imported_file(project, path)
      if imported then
        visit(imported)
      end
    end
  end
  if file then
    visit(file)
  end
  return files
end

--- Whether a file turns ManagePackageVersionsCentrally on or off; nil when it does not say. A
--- condition is not evaluated: turning it on under one counts, turning it off does not.
---@param path string
---@return boolean?
local function central_setting(path)
  local on
  for _, p in ipairs(require("nuget.xml").property(read(path) or "", "ManagePackageVersionsCentrally")) do
    local value = p.value:lower()
    if value == "true" then
      on = true
    elseif value == "false" and not p.conditional then
      on = false
    end
  end
  return on
end

--- The Directory.Packages.props files that manage a project's versions centrally, or nil. MSBuild
--- picks the closest one above the project; the others are those it imports. They apply when
--- ManagePackageVersionsCentrally is on: in the project, which can also opt out, in one of them,
--- or in Directory.Build.props.
---@param project string
---@return string[]?
function M.central_files(project)
  if cpm_cache[project] == nil then
    local files = with_imports(find_above("Directory.Packages.props", vim.fs.dirname(project)))
    local on
    if #files > 0 then
      local settings = { project }
      vim.list_extend(settings, files)
      vim.list_extend(settings, with_imports(find_above("Directory.Build.props", vim.fs.dirname(project))))
      for _, path in ipairs(settings) do
        on = central_setting(path)
        if on ~= nil then
          break
        end
      end
    end
    cpm_cache[project] = on and files or false
  end
  return cpm_cache[project] or nil
end

--- The closest of `central_files`, which is where `dotnet add` writes the versions.
---@param project string
---@return string?
function M.central_props(project)
  return (M.central_files(project) or {})[1]
end

---@class NugetCentralVersion
---@field file string the file with the PackageVersion
---@field version string as written: a version, a range, a property; several joined by `/`
---@field edit boolean? not one `dotnet add` can change: it refuses in an imported file, and adds
--- one more when there are several, each with its condition

--- The central version of a package that applies to a project, if there is one.
---@param project string
---@param id string
---@return NugetCentralVersion?
function M.central_version(project, id)
  local xml = require("nuget.xml")
  for i, file in ipairs(M.central_files(project) or {}) do
    local versions = {}
    for _, item in ipairs(items_of(file, "PackageVersion", id)) do
      table.insert(versions, (xml.version_of(item, "version") or {}).value)
    end
    if #versions > 0 then
      return { file = file, version = table.concat(versions, "/"), edit = i > 1 or #versions > 1 or nil }
    end
  end
end

--- Directory.Build.props above a project, nearest first, with the files it imports, then the
--- nearest Directory.Build.targets with its own.
---@param project string
---@return string[]
function M.build_files(project)
  local dir = vim.fs.dirname(project)
  local files = with_imports(find_above("Directory.Build.props", dir))
  for _, path in ipairs(with_imports(find_above("Directory.Build.targets", dir))) do
    if not vim.tbl_contains(files, path) then
      table.insert(files, path)
    end
  end
  return files
end

---@alias NugetOriginKind
---| "project"          Version on the PackageReference in the project
---| "override"         VersionOverride in the project, over a central version
---| "central"          PackageVersion in Directory.Packages.props
---| "imported"         PackageReference with a Version in Directory.Build.props/targets
---| "imported_central" PackageReference in Directory.Build.props, version in Directory.Packages.props
---| "global"           GlobalPackageReference in Directory.Packages.props
---| "unknown"          none of the above (a property, a condition, an import we do not follow)

---@class NugetOrigin
---@field kind NugetOriginKind
---@field file string? the file holding the version
---@field ref_file string? the file holding the PackageReference (or GlobalPackageReference) item
---@field edit boolean? a central version `dotnet add` cannot change (see NugetCentralVersion)

--- Where the version of a package reference of a project is written. This decides how to
--- change it: `dotnet add` handles the project and central cases, but refuses items in
--- imported files.
---@param project string
---@param id string
---@return NugetOrigin
function M.version_origin(project, id)
  local xml = require("nuget.xml")
  local central = M.central_props(project)
  ---@param kind NugetOriginKind
  ---@param ref_file string?
  local function in_central(kind, ref_file)
    local at = M.central_version(project, id)
    return { kind = kind, file = at and at.file or central, ref_file = ref_file, edit = at and at.edit }
  end

  for _, item in ipairs(items_of(project, "PackageReference", id)) do
    if xml.version_of(item, "versionoverride") then
      return { kind = "override", file = project, ref_file = project }
    elseif xml.version_of(item, "version") then
      return { kind = "project", file = project, ref_file = project }
    elseif central then
      return in_central("central", project)
    end
  end

  for _, file in ipairs(M.build_files(project)) do
    for _, item in ipairs(items_of(file, "PackageReference", id)) do
      if xml.version_of(item, "version") then
        return { kind = "imported", file = file, ref_file = file }
      elseif central then
        return in_central("imported_central", file)
      end
    end
  end

  if central then
    for _, file in ipairs(M.central_files(project) or {}) do
      if #items_of(file, "GlobalPackageReference", id) > 0 then
        return { kind = "global", file = file, ref_file = file }
      end
    end
    return in_central("central")
  end
  return { kind = "unknown" }
end

--- Whether changing a version of this origin changes it for other projects too.
---@param origin NugetOrigin
---@return boolean
function M.is_shared(origin)
  return origin.kind == "central"
    or origin.kind == "imported"
    or origin.kind == "imported_central"
    or origin.kind == "global"
end

function M.clear_cache()
  cpm_cache = {}
  text_cache = {}
  items_cache = {}
  above_cache = {}
end

return M
