local cli = require("nuget.cli")
local model = require("nuget.model")
local solution = require("nuget.solution")

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h")

local function fixture(name)
  return cli.decode(table.concat(vim.fn.readfile(root .. "/fixtures/" .. name), "\n"))
end

--- A model of the fixture solution: Api (Newtonsoft.Json 12.0.1 vulnerable, Serilog 2.10.0,
--- Microsoft.Azure.Storage.Blob deprecated) and Lib (Newtonsoft.Json 13.0.1, Serilog 3.0.0).
local function solution_model()
  local m = model.new()
  for kind, file in pairs({
    plain = "list_plain.json",
    outdated = "list_outdated.json",
    vulnerable = "list_vulnerable.json",
    deprecated = "list_deprecated.json",
  }) do
    model.apply(m, kind, fixture(file))
  end
  return m
end

local function ids(list)
  return vim.tbl_map(function(pkg)
    return pkg.id
  end, list)
end

describe("model", function()
  before_each(function()
    solution.clear_cache()
  end)

  it("lists the projects by name", function()
    local m = solution_model()
    assert.same({ "Api", "Lib" }, vim.tbl_map(solution.project_name, m.projects))
  end)

  it("merges the direct references of every project", function()
    local m = solution_model()
    assert.same({ "Microsoft.Azure.Storage.Blob", "Newtonsoft.Json", "Serilog" }, ids(model.installed(m)))
    local json = m.packages["newtonsoft.json"]
    assert.same({ "13.0.1", "12.0.1" }, model.versions(json))
    assert.same({ "net8.0" }, json.projects["/repo/A/Api/Api.csproj"].frameworks)
  end)

  it("knows the latest version from the outdated report", function()
    local m = solution_model()
    assert.equals("13.0.4", m.packages["newtonsoft.json"].latest)
    assert.equals("4.4.0", m.packages["serilog"].latest)
    assert.is_nil(m.packages["microsoft.azure.storage.blob"].latest)
  end)

  it("does not treat an unavailable latest version as a version number", function()
    local report = fixture("list_outdated.json")
    for _, project in ipairs(report.projects) do
      project.frameworks[1].topLevelPackages[1].latestVersion = "Not found at the sources"
    end
    local m = model.new()
    model.apply(m, "plain", fixture("list_plain.json"))
    model.apply(m, "outdated", report)

    assert.is_nil(m.packages["newtonsoft.json"].latest)
    assert.equals("4.4.0", m.packages.serilog.latest)
  end)

  it("keeps quick results when the outdated report has problems", function()
    local report = fixture("list_outdated.json")
    report.problems = { "A feed could not be reached" }
    for _, project in ipairs(report.projects) do
      local packages = project.frameworks[1].topLevelPackages
      packages[1].latestVersion = "Not found at the sources"
    end
    for _, hint_first in ipairs({ true, false }) do
      local m = model.new()
      model.apply(m, "plain", fixture("list_plain.json"))
      if hint_first then
        model.hint_latest(m, "Newtonsoft.Json", "13.0.4")
        model.hint_latest(m, "Serilog", "9.0.0")
      end
      model.apply(m, "outdated", report)
      if not hint_first then
        model.hint_latest(m, "Newtonsoft.Json", "13.0.4")
        model.hint_latest(m, "Serilog", "9.0.0")
      end
      assert.equals("13.0.4", m.packages["newtonsoft.json"].latest)
      assert.equals("4.4.0", m.packages.serilog.latest)
      assert.is_nil(m.packages.serilog.latest_hint)
    end
  end)

  it("drops an unlisted quick result after a complete outdated report", function()
    local report = {
      projects = {
        {
          path = "Test.csproj",
          frameworks = {
            {
              framework = "net8.0",
              topLevelPackages = {
                { id = "SQLitePCL.raw", requestedVersion = "0.9.2", resolvedVersion = "0.9.2" },
              },
            },
          },
        },
      },
    }
    local entry = report.projects[1].frameworks[1].topLevelPackages[1]
    local available = { "0.9.2", "0.9.3" }
    for _, hint_first in ipairs({ true, false }) do
      local m = model.new()
      model.apply(m, "plain", report)
      if hint_first then
        model.hint_latest(m, entry.id, "0.9.3", available)
      end
      entry.latestVersion = "Not found at the sources"
      model.apply(m, "outdated", report)
      if not hint_first then
        model.hint_latest(m, entry.id, "0.9.3", available)
      end
      local p = m.packages["sqlitepcl.raw"]
      assert.is_nil(p.latest)
      assert.is_nil(p.latest_hint)
      assert.same(available, p.available)
      assert.is_false(model.has_update(p))
    end
  end)

  describe("with a version per target framework", function()
    local function entry(id, requested, resolved, extra)
      return vim.tbl_extend("force", {
        id = id,
        requestedVersion = requested,
        resolvedVersion = resolved or requested,
      }, extra or {})
    end
    local function report(net8, net6, transitive)
      return {
        projects = {
          {
            path = "/M.csproj",
            frameworks = {
              { framework = "net8.0", topLevelPackages = net8 },
              { framework = "net6.0", topLevelPackages = net6, transitivePackages = transitive },
            },
          },
        },
      }
    end

    it("keeps each version, and judges an update from the lowest", function()
      local m = model.new()
      model.apply(
        m,
        "transitive",
        report(
          { entry("A", "13.0.4"), entry("Same", "1.0.0"), entry("Mixed", "2.0.0") },
          { entry("A", "12.0.1"), entry("Same", "1.0.0") },
          { { id = "Mixed", resolvedVersion = "1.0.0" } }
        )
      )
      local a = m.packages.a
      assert.same({ "13.0.4", "12.0.1" }, model.versions(a))
      assert.is_true(model.is_inconsistent(a))
      assert.equals("12.0.1 net6.0, 13.0.4 net8.0", model.describe(a.projects["/M.csproj"]))
      a.latest = "13.0.4"
      assert.is_true(model.has_update(a))
      assert.equals("major", model.bump(a))
      -- 12.0.3 would take net8.0 back from 13.0.4
      a.available = { "12.0.1", "12.0.3", "13.0.4" }
      assert.is_nil(model.safe_update(a))
      local resolved = vim.tbl_map(function(r)
        return r.version
      end, model.resolutions(a))
      assert.same({ "12.0.1", "13.0.4" }, resolved)
      -- One version in both is not split
      assert.is_nil(m.packages.same.projects["/M.csproj"].split)
      assert.same({ "net8.0", "net6.0" }, m.packages.same.projects["/M.csproj"].frameworks)
      -- Direct for one framework, transitive for the other: both are checked
      assert.equals(2, #model.resolutions(m.packages.mixed))
    end)

    it("knows which version is vulnerable", function()
      local m = model.new()
      model.apply(m, "transitive", report({ entry("A", "13.0.4") }, { entry("A", "12.0.1") }))
      model.add_vulnerabilities(m, "A", "/M.csproj", { { severity = "High", url = "u" } }, "12.0.1")
      assert.same({ ["12.0.1"] = true }, m.packages.a.vulnerable_versions)
      local lines = vim.tbl_map(
        function(l)
          return l.text
        end,
        require("nuget.ui.view").details(
          { kind = "package", package = m.packages.a },
          { model = m, icons = require("nuget").default_config.icons },
          30
        )
      )
      local text = table.concat(lines, "\n")
      local icon = require("nuget").default_config.icons.vulnerable
      assert.matches("  M  12.0.1  net6.0 " .. icon, text, 1, true)
      assert.matches("\n     13.0.4  net8.0\n", text, 1, true)
    end)

    it("leaves versions that are there on purpose out of an update of everything", function()
      local m = model.new()
      model.apply(m, "transitive", {
        projects = vim.tbl_map(function(p)
          return { path = p[1], frameworks = { { framework = "net8.0", topLevelPackages = { p[2] } } } }
        end, {
          { "/Pin.csproj", entry("A", "[12.0.1]", "12.0.1") },
          { "/Range.csproj", entry("A", "[12.0.1, 13.0.0)", "12.0.1") },
          { "/Float.csproj", entry("A", "12.*", "12.0.3") },
          { "/Plain.csproj", entry("A", "12.0.1") },
        }),
      })
      local a = m.packages.a
      a.latest = "13.0.4"
      local groups, missing, held = model.update_plan(a, "major")
      assert.same({ "/Plain.csproj" }, groups[1].projects)
      assert.is_nil(missing)
      assert.same({ "/Float.csproj", "/Pin.csproj", "/Range.csproj" }, held)

      a.projects["/Plain.csproj"] = nil
      groups, missing = model.update_plan(a, "major")
      assert.same({}, groups)
      assert.equals("held", missing)
    end)

    it("holds a shared version for all its projects when one of them is held", function()
      local m = model.new()
      model.apply(m, "transitive", report({ entry("A", "13.0.3") }, { entry("A", "12.0.1") }))
      local a = m.packages.a
      a.latest = "13.0.4"
      local origin = { kind = "central", file = "/D.props" }
      a.projects["/M.csproj"].origin = origin
      a.projects["/B.csproj"] = { requested = "13.0.3", resolved = "13.0.3", frameworks = {}, origin = origin }
      a.projects["/C.csproj"] = { requested = "13.0.3", resolved = "13.0.3", frameworks = {} }
      local groups, _, held = model.update_plan(a, "major")
      assert.same({ "/C.csproj" }, groups[1].projects)
      assert.same({ "/B.csproj", "/M.csproj" }, held)
    end)
  end)

  it("finds the projects to update", function()
    local m = solution_model()
    local paths = model.projects_below(m.packages["newtonsoft.json"], "13.0.1")
    assert.same({ "/repo/A/Api/Api.csproj" }, paths)
  end)

  it("lists updates with vulnerable packages first", function()
    local m = solution_model()
    assert.same({ "Newtonsoft.Json", "Serilog" }, ids(model.updates(m)))
  end)

  it("records vulnerabilities and where they are", function()
    local m = solution_model()
    local json = m.packages["newtonsoft.json"]
    assert.equals(1, #json.vulnerabilities)
    assert.equals("High", json.vulnerabilities[1].severity)
    assert.matches("GHSA%-5crp%-9r3c%-p9vr", json.vulnerabilities[1].url)
    assert.is_true(json.vulnerable_in["/repo/A/Api/Api.csproj"])
    assert.is_nil(json.vulnerable_in["/repo/A/Lib/Lib.csproj"])
    local rank, severity = model.severity(json)
    assert.equals(3, rank)
    assert.equals("High", severity)
  end)

  it("records deprecations with their alternative", function()
    local m = solution_model()
    local blob = m.packages["microsoft.azure.storage.blob"]
    assert.same({ "Legacy" }, blob.deprecation.reasons)
    assert.equals("Azure.Storage.Blobs", blob.deprecation.alternative)
  end)

  it("finds packages referenced at different versions", function()
    local m = solution_model()
    assert.same({ "Newtonsoft.Json", "Serilog" }, ids(model.inconsistent(m)))
  end)

  it("keeps transitive packages apart from direct ones", function()
    local m = model.new()
    model.apply(m, "plain", fixture("list_plain.json"))
    model.apply(m, "transitive", fixture("list_transitive.json"))
    local storage = m.packages["microsoft.azure.storage.common"]
    assert.is_false(model.is_direct(storage))
    assert.equals("11.2.3", storage.transitive["/repo/A/Api/Api.csproj"])
    assert.is_false(vim.tbl_contains(ids(model.installed(m)), "Microsoft.Azure.Storage.Common"))
  end)

  it("lists vulnerable transitive packages, which need a direct reference to fix", function()
    local m = model.new()
    model.apply(m, "plain", fixture("list_plain.json"))
    model.apply(m, "vulnerable", {
      projects = {
        {
          path = "/repo/A/Lib/Lib.csproj",
          frameworks = {
            {
              framework = "net8.0",
              transitivePackages = {
                {
                  id = "System.Text.Json",
                  resolvedVersion = "8.0.0",
                  vulnerabilities = { { severity = "Critical", advisoryurl = "https://example.com/a" } },
                },
              },
            },
          },
        },
      },
    })
    assert.same({ "System.Text.Json" }, ids(model.transitive_vulnerable(m)))
    assert.same({}, ids(model.updates(m)))
  end)

  it("gives the same result whatever order the reports arrive in", function()
    local m = model.new()
    for _, pair in ipairs({
      { "deprecated", "list_deprecated.json" },
      { "outdated", "list_outdated.json" },
      { "vulnerable", "list_vulnerable.json" },
      { "plain", "list_plain.json" },
    }) do
      model.apply(m, pair[1], fixture(pair[2]))
    end
    local reference = solution_model()
    assert.same(ids(model.installed(reference)), ids(model.installed(m)))
    assert.same(ids(model.updates(reference)), ids(model.updates(m)))
    assert.equals(reference.packages["newtonsoft.json"].latest, m.packages["newtonsoft.json"].latest)
  end)
end)

describe("central package management", function()
  local dir

  before_each(function()
    solution.clear_cache()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/Web", "p")
    vim.fn.mkdir(dir .. "/Legacy", "p")
    vim.fn.writefile({
      "<Project>",
      "  <PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>",
      "</Project>",
    }, dir .. "/Directory.Packages.props")
    vim.fn.writefile({ '<Project Sdk="Microsoft.NET.Sdk" />' }, dir .. "/Web/Web.csproj")
    vim.fn.writefile({
      '<Project Sdk="Microsoft.NET.Sdk">',
      "  <PropertyGroup><ManagePackageVersionsCentrally>false</ManagePackageVersionsCentrally></PropertyGroup>",
      "</Project>",
    }, dir .. "/Legacy/Legacy.csproj")
  end)

  after_each(function()
    vim.fn.delete(dir, "rf")
  end)

  it("finds the Directory.Packages.props above a project", function()
    assert.equals(
      vim.fs.normalize(dir .. "/Directory.Packages.props"),
      solution.central_props(dir .. "/Web/Web.csproj")
    )
  end)

  it("respects a project that opts out", function()
    assert.is_nil(solution.central_props(dir .. "/Legacy/Legacy.csproj"))
  end)

  it("records where each project takes its version from", function()
    local function report(paths)
      local projects = {}
      for _, path in ipairs(paths) do
        table.insert(projects, {
          path = path,
          frameworks = {
            { framework = "net8.0", topLevelPackages = { { id = "Serilog", requestedVersion = "4.4.0" } } },
          },
        })
      end
      return { projects = projects }
    end
    local m = model.new()
    model.apply(m, "plain", report({ dir .. "/Web/Web.csproj", dir .. "/Legacy/Legacy.csproj" }))
    local serilog = m.packages.serilog
    -- Web takes its version from Directory.Packages.props, Legacy opted out
    assert.equals("central", serilog.projects[dir .. "/Web/Web.csproj"].origin.kind)
    assert.equals("unknown", serilog.projects[dir .. "/Legacy/Legacy.csproj"].origin.kind)
    assert.equals(vim.fs.normalize(dir .. "/Directory.Packages.props"), serilog.central)
  end)
end)

describe("cli output", function()
  it("decodes JSON preceded by other output", function()
    local data =
      cli.decode('  Determining projects to restore...\nwarn : something\n{ "version": 1, "projects": [] }\n')
    assert.same({ version = 1, projects = {} }, data)
  end)

  it("returns nil when there is no JSON", function()
    assert.is_nil(cli.decode("error: something went wrong"))
  end)

  it("picks the error line from a failed command", function()
    local msg = cli.error_message(
      "",
      "Restoring...\nerror: NU1101: Unable to find package Nope. No packages exist with this id\n"
    )
    assert.matches("Unable to find package Nope", msg)
  end)
end)

describe("update kinds", function()
  -- Newtonsoft.Json: 12.0.1 in Api, 13.0.1 in Lib, latest 13.0.4. Serilog: 2.10.0 and 3.0.0,
  -- latest 4.4.0.
  local API, LIB = "/repo/A/Api/Api.csproj", "/repo/A/Lib/Lib.csproj"
  local function pkg(m, id)
    return m.packages[id:lower()]
  end

  it("judges an update by the lowest version it changes", function()
    local m = solution_model()
    assert.equals("12.0.1", model.update_base(pkg(m, "Newtonsoft.Json")))
    assert.equals("major", model.bump(pkg(m, "Newtonsoft.Json")), "12.0.1 → 13.0.4, though Lib only gets a patch")
    assert.is_nil(model.bump(pkg(m, "Microsoft.Azure.Storage.Blob")), "no update")
  end)

  it("goes to the latest version everywhere when it is within the limit", function()
    local m = solution_model()
    local groups, missing = model.update_plan(pkg(m, "Newtonsoft.Json"), "major")
    assert.is_nil(missing)
    assert.equals(1, #groups)
    assert.equals("13.0.4", groups[1].version)
    assert.equals("major", groups[1].bump)
    assert.same({ API, LIB }, groups[1].projects)
    assert.equals("major", model.plan_bump(groups))
  end)

  it("decides each project from its own version under a limit, once the versions are known", function()
    local m = solution_model()
    local json = pkg(m, "Newtonsoft.Json")
    local groups, missing = model.update_plan(json, "minor")
    assert.same({}, groups)
    assert.equals("versions", missing, "the outdated report names only the latest version")

    model.hint_latest(m, "Newtonsoft.Json", "13.0.4", { "12.0.1", "12.0.3", "13.0.1", "13.0.4" })
    assert.equals("13.0.4", json.latest, "the outdated report still decides the latest")
    groups, missing = model.update_plan(json, "minor")
    assert.is_nil(missing)
    -- Api stays on 12.x; Lib, already on 13.x, still gets its patch
    assert.same({
      { version = "12.0.3", bump = "patch", projects = { API } },
      { version = "13.0.4", bump = "patch", projects = { LIB } },
    }, groups)
    assert.equals("patch", model.plan_bump(groups))
    assert.equals("12.0.3", model.safe_update(json))
  end)

  it("keeps the versions it was given until it is given others", function()
    local m = solution_model()
    local json = pkg(m, "Newtonsoft.Json")
    model.hint_latest(m, "Newtonsoft.Json", "13.0.4", { "12.0.3", "13.0.4" })
    model.hint_latest(m, "Newtonsoft.Json", "13.0.4", nil)
    assert.same({ "12.0.3", "13.0.4" }, json.available)
    model.hint_latest(m, "Newtonsoft.Json", "13.0.5", { "12.0.4", "13.0.5" })
    assert.same({ "12.0.4", "13.0.5" }, json.available)
  end)

  it("knows when a limit leaves nothing to update", function()
    local m = solution_model()
    model.hint_latest(m, "Serilog", "4.4.0", { "2.10.0", "3.0.0", "4.4.0" })
    local groups, missing = model.update_plan(pkg(m, "Serilog"), "minor")
    assert.same({}, groups)
    assert.is_nil(missing)
    assert.is_nil(model.plan_bump(groups))
    assert.is_nil(model.safe_update(pkg(m, "Serilog")))
  end)

  it("offers no same-major version before the versions are known", function()
    local m = solution_model()
    assert.is_nil(model.safe_update(pkg(m, "Newtonsoft.Json")))
  end)

  it("stays on stable versions unless prereleases are asked for", function()
    local m = solution_model()
    local json = pkg(m, "Newtonsoft.Json")
    model.hint_latest(m, "Newtonsoft.Json", "13.0.4", { "12.0.1", "12.0.3", "12.1.0-beta1", "13.0.4" })
    assert.equals("12.0.3", model.safe_update(json))
    assert.equals("12.1.0-beta1", model.safe_update(json, true))
  end)

  it("leaves out a version it cannot read, and does not let it lift the limit", function()
    local m = solution_model()
    local json = pkg(m, "Newtonsoft.Json")
    json.projects[API].requested, json.projects[API].resolved = "$(JsonVersion)", nil
    model.hint_latest(m, "Newtonsoft.Json", "13.0.4", { "12.0.1", "12.0.3", "13.0.1", "13.0.4" })
    assert.equals("13.0.1", model.update_base(json), "judged by the version it can read")
    assert.equals("patch", model.bump(json))
    assert.same({ { version = "13.0.4", bump = "patch", projects = { LIB } } }, (model.update_plan(json, "patch")))
    -- With no limit it still updates, as the biggest jump there can be
    local groups = model.update_plan(json, "major")
    local projects = vim.list_slice(groups[1].projects)
    table.sort(projects)
    assert.same({ API, LIB }, projects)
    assert.is_true(groups[1].unreadable)
    assert.equals("major", model.plan_bump(groups))
  end)

  it("plans nothing under a limit when no version can be read", function()
    local m = solution_model()
    local json = pkg(m, "Newtonsoft.Json")
    for _, ref in pairs(json.projects) do
      ref.requested, ref.resolved = "$(JsonVersion)", nil
    end
    model.hint_latest(m, "Newtonsoft.Json", "13.0.4", { "12.0.3", "13.0.4" })
    assert.is_nil(model.bump(json))
    local groups, missing = model.update_plan(json, "minor")
    assert.same({}, groups)
    assert.equals("unreadable", missing)
  end)
end)
