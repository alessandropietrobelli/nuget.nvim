local plan = require("nuget.plan")
local solution = require("nuget.solution")
local xml = require("nuget.xml")

describe("xml", function()
  local text = table.concat({
    "<Project>",
    '  <!-- <PackageReference Include="Serilog" Version="1.0.0" /> -->',
    "  <ItemGroup>",
    '    <PackageReference Include="Serilog" Version="2.10.0" />',
    '    <PackageReference Include="Newtonsoft.Json">',
    "      <Version>12.0.1</Version>",
    "    </PackageReference>",
    "    <PackageReference Include='Polly' VersionOverride='7.2.0' />",
    '    <PackageReference Include="Dapper" Version="$(DapperVersion)" />',
    '    <PackageReference Include="A;B" Version="1.0.0" />',
    "  </ItemGroup>",
    "</Project>",
    "",
  }, "\n")

  it("finds items by id, ignoring comments and case", function()
    assert.equals(1, #xml.find(text, "PackageReference", "serilog"))
    assert.equals(0, #xml.find(text, "PackageReference", "Nope"))
    assert.equals(1, #xml.find(text, "PackageReference", "B"))
  end)

  it("lists every item of the tags asked, in file order", function()
    local items = xml.items('<PackageVersion Include="B" Version="2" /><PackageReference Include="A" />', {
      "PackageReference",
      "PackageVersion",
    })
    assert.same({ "PackageVersion", "PackageReference" }, { items[1].tag, items[2].tag })
  end)

  it("reads versions from attributes and child elements", function()
    assert.equals("2.10.0", xml.version_of(xml.find(text, "PackageReference", "Serilog")[1], "version").value)
    assert.equals("12.0.1", xml.version_of(xml.find(text, "PackageReference", "Newtonsoft.Json")[1], "version").value)
    assert.equals("7.2.0", xml.version_of(xml.find(text, "PackageReference", "Polly")[1], "versionoverride").value)
  end)

  it("changes only the version it is asked to", function()
    local out = xml.set_version(text, "PackageReference", "Serilog", "version", "4.4.0")
    assert.matches('<PackageReference Include="Serilog" Version="4.4.0" />', out, 1, true)
    -- The commented-out copy is left alone
    assert.matches('<PackageReference Include="Serilog" Version="1.0.0" />', out, 1, true)
    assert.equals(#text - 1, #out) -- "2.10.0" -> "4.4.0", nothing else moved

    out = xml.set_version(text, "PackageReference", "Newtonsoft.Json", "version", "13.0.4")
    assert.matches("<Version>13.0.4</Version>", out, 1, true)

    out = xml.set_version(text, "PackageReference", "Polly", "versionoverride", "8.0.0")
    assert.matches("VersionOverride='8.0.0'", out, 1, true)
  end)

  it("changes every version a package is given under a condition", function()
    local conditional = '<PackageVersion Include="A" Version="1.0.0" Condition="x" />\n'
      .. '<PackageVersion Include="B" Version="1.0.0" />\n<PackageVersion Include="A" Version="12.0.0" Condition="y" />'
    local out = xml.set_version(conditional, "PackageVersion", "A", "version", "13.0.4")
    assert.equals(2, select(2, out:gsub('Include="A" Version="13%.0%.4"', "")))
    assert.matches('Include="B" Version="1.0.0"', out, 1, true)
  end)

  it("refuses to overwrite an MSBuild property", function()
    local out, err = xml.set_version(text, "PackageReference", "Dapper", "version", "2.1.0")
    assert.is_nil(out)
    assert.matches("DapperVersion", err)
  end)

  it("adds a reference next to the others, or in a group of its own", function()
    assert.equals(
      (
        text:gsub(
          'Version="1.0.0" />\n  </ItemGroup>',
          'Version="1.0.0" />\n    <PackageReference Include="New" />\n  </ItemGroup>'
        )
      ),
      xml.add_reference(text, "New")
    )
    assert.equals(text, xml.add_reference(text, "serilog"), "already there")
    local own = '  <ItemGroup>\n    <PackageReference Include="New" />\n  </ItemGroup>\n</Project>\n'
    for _, before in ipairs({
      "<Project>\n",
      "<Project>\n  <ItemGroup Condition=\"'$(A)' == ''\">\n    <PackageReference Include=\"A\" />\n  </ItemGroup>\n",
    }) do
      assert.equals(before .. own, xml.add_reference(before .. "</Project>\n", "New"))
    end
    local windows = xml.add_reference("<Project>\r\n</Project>", "New")
    assert.is_nil(windows:gsub("\r\n", ""):find("\n"))
    assert.is_nil(xml.add_reference("<Project />", "New"))
  end)

  it("removes an item with its line", function()
    local out = xml.remove(text, "PackageReference", "Serilog")
    assert.is_nil(out:find('Include="Serilog" Version="2.10.0"', 1, true))
    assert.is_not_nil(out:find('<ItemGroup>\n    <PackageReference Include="Newtonsoft.Json">', 1, true))
    out = xml.remove(text, "PackageReference", "Newtonsoft.Json")
    assert.is_nil(out:find("Newtonsoft", 1, true))
    assert.is_nil(out:find("<Version>12.0.1</Version>", 1, true))
  end)

  it("reads items with a > inside an attribute", function()
    local conditional = table.concat({
      [[<PackageReference Include="A" Condition="'$(V)' > '1'" Version="1.0.0" />]],
      [[<PackageReference Condition="'$(V)' > '1'" Include="B">]],
      [[  <Version Condition="'$(V)' > '2'">2.0.0</Version>]],
      [[  <PrivateAssets />]],
      [[</PackageReference>]],
      [[<PackageReference Include="C" Version="3.0.0" />]],
    }, "\n")
    local found = {}
    for _, item in ipairs(xml.items(conditional, { "PackageReference" })) do
      table.insert(found, item.attrs.include.value .. " " .. xml.version_of(item, "version").value)
    end
    assert.same({ "A 1.0.0", "B 2.0.0", "C 3.0.0" }, found)
    local out = xml.set_version(conditional, "PackageReference", "B", "version", "2.1.0")
    assert.equals((conditional:gsub("2%.0%.0", "2.1.0")), out)
    assert.equals(3, #vim.split(xml.remove(conditional, "PackageReference", "B"), "\n", { trimempty = true }) + 1)
  end)

  it("removes an item with its line from a file with Windows line endings", function()
    local out = xml.remove(text:gsub("\n", "\r\n"), "PackageReference", "Serilog")
    assert.equals((xml.remove(text, "PackageReference", "Serilog"):gsub("\n", "\r\n")), out)
  end)

  it("will not remove one package of a list", function()
    local out, err = xml.remove(text, "PackageReference", "B")
    assert.is_nil(out)
    assert.matches("together with other packages", err)
  end)
end)

describe("finding the solution", function()
  it("works in folders whose names mean something in a glob", function()
    for _, name in ipairs({ "a,b", "a[1]", "a{b,c}", "a*b", "a b" }) do
      local dir = vim.fs.normalize(vim.fn.tempname()) .. "/" .. name
      vim.fn.mkdir(dir .. "/src/Api.sln", "p")
      vim.fn.writefile({}, dir .. "/B.slnx")
      vim.fn.writefile({}, dir .. "/A.sln")
      vim.fn.writefile({}, dir .. "/A.sln.DotSettings")
      vim.fn.writefile({}, dir .. "/._A.sln")
      assert.same({ dir .. "/A.sln", dir .. "/B.slnx" }, solution.find_solutions(dir .. "/src"), name)
      vim.fn.delete(vim.fs.dirname(dir), "rf")
    end
  end)
end)

describe("version origin", function()
  local dir

  local function write(path, lines)
    vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. path), "p")
    vim.fn.writefile(lines, dir .. "/" .. path)
  end

  before_each(function()
    solution.clear_cache()
    dir = vim.fs.normalize(vim.fn.tempname())
  end)

  after_each(function()
    vim.fn.delete(dir, "rf")
  end)

  it("knows every place a version can be written", function()
    write("Directory.Packages.props", {
      "<Project>",
      "  <PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>",
      '  <ItemGroup><PackageVersion Include="Serilog" Version="2.10.0" /></ItemGroup>',
      '  <ItemGroup><GlobalPackageReference Include="Analyzers" Version="8.0.0" /></ItemGroup>',
      "</Project>",
    })
    write("Directory.Build.props", {
      "<Project><ItemGroup>",
      '  <PackageReference Include="Imported" Version="1.0.0" />',
      '  <PackageReference Include="ImportedCentral" />',
      "</ItemGroup></Project>",
    })
    write("Web/Web.csproj", {
      '<Project Sdk="Microsoft.NET.Sdk"><ItemGroup>',
      '  <PackageReference Include="Serilog" />',
      '  <PackageReference Include="Polly" VersionOverride="7.2.0" />',
      "</ItemGroup></Project>",
    })
    local web = dir .. "/Web/Web.csproj"
    local props = dir .. "/Directory.Packages.props"
    local build = dir .. "/Directory.Build.props"
    assert.same({ kind = "central", file = props, ref_file = web }, solution.version_origin(web, "Serilog"))
    assert.same({ kind = "override", file = web, ref_file = web }, solution.version_origin(web, "Polly"))
    assert.same({ kind = "imported", file = build, ref_file = build }, solution.version_origin(web, "Imported"))
    assert.same(
      { kind = "imported_central", file = props, ref_file = build },
      solution.version_origin(web, "ImportedCentral")
    )
    assert.same({ kind = "global", file = props, ref_file = props }, solution.version_origin(web, "Analyzers"))
  end)

  it("knows a version in the project itself", function()
    write(
      "Api/Api.csproj",
      { '<Project><ItemGroup><PackageReference Include="Serilog" Version="2.10.0" /></ItemGroup></Project>' }
    )
    local api = dir .. "/Api/Api.csproj"
    assert.same({ kind = "project", file = api, ref_file = api }, solution.version_origin(api, "Serilog"))
  end)

  local ON = "<PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>"
  local ABOVE = '<Import Project="$([MSBuild]::GetPathOfFileAbove('
    .. 'Directory.Packages.props, $(MSBuildThisFileDirectory)..))" />'
  local SERILOG = '<ItemGroup><PackageVersion Include="Serilog" Version="2.10.0" /></ItemGroup>'

  it("recognises central management wherever it is turned on", function()
    local function case(name, files, central)
      for path, text in pairs(files) do
        write(name .. "/" .. path, { "<Project>", text, "</Project>" })
      end
      local api = dir .. "/" .. name .. "/src/Api/Api.csproj"
      if not files["src/Api/Api.csproj"] then
        write(name .. "/src/Api/Api.csproj", { "<Project />" })
      end
      local expected = central and (dir .. "/" .. name .. "/" .. central) or nil
      assert.equals(expected, solution.central_props(api), name)
    end
    case("props", { ["Directory.Packages.props"] = ON }, "Directory.Packages.props")
    case("build", {
      ["Directory.Packages.props"] = SERILOG,
      ["Directory.Build.props"] = ON,
    }, "Directory.Packages.props")
    case("parent", {
      ["Directory.Packages.props"] = ON .. SERILOG,
      ["src/Directory.Packages.props"] = ABOVE,
    }, "src/Directory.Packages.props")
    case("relative", {
      ["eng/central.props"] = ON,
      ["Directory.Packages.props"] = '<Import Project="eng\\central.props" />',
    }, "Directory.Packages.props")
    case("condition", {
      ["Directory.Packages.props"] = "<PropertyGroup><ManagePackageVersionsCentrally "
        .. "Condition=\"'$(ManagePackageVersionsCentrally)' == ''\">true"
        .. "</ManagePackageVersionsCentrally></PropertyGroup>",
    }, "Directory.Packages.props")
    case("project", {
      ["Directory.Packages.props"] = SERILOG,
      ["src/Api/Api.csproj"] = ON,
    }, "Directory.Packages.props")
    case("opted_out", {
      ["Directory.Packages.props"] = ON,
      ["src/Api/Api.csproj"] = ON:gsub("true", "false"),
    }, nil)
    case("off", { ["Directory.Packages.props"] = SERILOG }, nil)
    case("commented", { ["Directory.Packages.props"] = "<!-- " .. ON .. " -->" }, nil)
    case("no_file", { ["Directory.Build.props"] = ON }, nil)
  end)

  it("lets one project of a folder opt out, not the others", function()
    write("Directory.Packages.props", { "<Project>", ON, "</Project>" })
    write("Out.csproj", { "<Project>", (ON:gsub("true", "false")), "</Project>" })
    write("In.csproj", { "<Project />" })
    assert.is_nil(solution.central_props(dir .. "/Out.csproj"))
    assert.is_not_nil(solution.central_props(dir .. "/In.csproj"))
  end)

  it("finds a central version in the file it is written in", function()
    write("Directory.Packages.props", { "<Project>", ON, SERILOG, "</Project>" })
    write("src/Directory.Packages.props", {
      "<Project>",
      ABOVE,
      '<ItemGroup><PackageVersion Include="Polly" Version="8.0.0" /></ItemGroup>',
      "</Project>",
    })
    write("src/Api/Api.csproj", {
      '<Project><ItemGroup><PackageReference Include="Serilog" /><PackageReference Include="Polly" />',
      "</ItemGroup></Project>",
    })
    local api = dir .. "/src/Api/Api.csproj"
    assert.same(
      { kind = "central", file = dir .. "/Directory.Packages.props", ref_file = api, edit = true },
      solution.version_origin(api, "Serilog")
    )
    assert.same(
      { kind = "central", file = dir .. "/src/Directory.Packages.props", ref_file = api },
      solution.version_origin(api, "Polly")
    )
  end)

  it("does not loop on files that import each other", function()
    write("Directory.Packages.props", { '<Project><Import Project="b.props" />', ON, "</Project>" })
    write("b.props", { '<Project><Import Project="Directory.Packages.props" /></Project>' })
    write("Api.csproj", { "<Project />" })
    assert.equals(2, #solution.central_files(dir .. "/Api.csproj"))
  end)

  it("goes through a project once for all its packages", function()
    write("Api.csproj", {
      '<Project><ItemGroup><PackageReference Include="A" Version="1" /><PackageReference Include="B;C" Version="2" />',
      "</ItemGroup></Project>",
    })
    local api, items, passes = dir .. "/Api.csproj", xml.items, 0
    xml.items = function(text, tags)
      passes = passes + (tags[1] == "PackageReference" and 1 or 0)
      return items(text, tags)
    end
    local kinds = vim.tbl_map(function(id)
      return solution.version_origin(api, id).kind
    end, { "A", "b", "C", "D" })
    xml.items = items
    assert.same({ "project", "project", "project", "unknown" }, kinds)
    assert.equals(1, passes)
  end)

  it("follows a Directory.Build.props that imports the one above it", function()
    write(
      "Directory.Build.props",
      { '<Project><ItemGroup><PackageReference Include="Root" Version="1.0.0" /></ItemGroup></Project>' }
    )
    write("src/Directory.Build.props", {
      "<Project>",
      '  <Import Project="$([MSBuild]::GetPathOfFileAbove('
        .. "'Directory.Build.props', '$(MSBuildThisFileDirectory)../'))\" />",
      "</Project>",
    })
    write("src/Api/Api.csproj", { "<Project />" })
    local origin = solution.version_origin(dir .. "/src/Api/Api.csproj", "Root")
    assert.equals("imported", origin.kind)
    assert.equals(dir .. "/Directory.Build.props", origin.file)
  end)
end)

describe("plan", function()
  local function pkg(origins)
    local projects = {}
    for path, origin in pairs(origins) do
      projects[path] = { requested = "1.0.0", resolved = "1.0.0", frameworks = { "net8.0" }, origin = origin }
    end
    return { id = "Pkg", projects = projects, transitive = {}, vulnerabilities = {}, vulnerable_in = {} }
  end

  local function kinds(steps)
    return vim.tbl_map(function(s)
      return s.kind .. ":" .. (s.project or s.file) .. (s.tag and (":" .. s.tag) or "")
    end, steps)
  end

  it("uses dotnet add per project for project versions and overrides", function()
    local p = pkg({
      ["/A.csproj"] = { kind = "project", file = "/A.csproj" },
      ["/B.csproj"] = { kind = "override", file = "/B.csproj" },
    })
    assert.same({ "add:/A.csproj", "add:/B.csproj" }, kinds(plan.set_version(p, "2.0.0", { "/A.csproj", "/B.csproj" })))
  end)

  it("updates a central version once, through a project that uses it", function()
    local p = pkg({
      ["/A.csproj"] = { kind = "central", file = "/D.props" },
      ["/B.csproj"] = { kind = "central", file = "/D.props" },
      ["/C.csproj"] = { kind = "override", file = "/C.csproj" },
    })
    local steps = plan.set_version(p, "2.0.0", { "/C.csproj", "/A.csproj", "/B.csproj" })
    -- The override is updated in its project, the central version through A, never through C
    assert.same({ "add:/C.csproj", "add:/A.csproj" }, kinds(steps))
    assert.same({ "/A.csproj", "/B.csproj" }, steps[2].shared_with)
  end)

  it("changes once a central version some projects reference through Directory.Build.props", function()
    local p = pkg({
      ["/A.csproj"] = { kind = "central", file = "/D.props", ref_file = "/A.csproj" },
      ["/B.csproj"] = { kind = "imported_central", file = "/D.props", ref_file = "/Directory.Build.props" },
    })
    local steps = plan.set_version(p, "2.0.0", { "/A.csproj" })
    assert.same({ "/B.csproj" }, plan.also_affected(steps, { "/A.csproj" }))
    assert.equals(1, #plan.set_version(p, "2.0.0", { "/A.csproj", "/B.csproj" }))
    -- Removing the reference of A leaves B alone
    assert.same({}, plan.also_affected(plan.remove(p, { "/A.csproj" }), { "/A.csproj" }))
  end)

  it("edits a central version kept in an imported file", function()
    local p = pkg({ ["/A.csproj"] = { kind = "central", file = "/D.props", ref_file = "/A.csproj", edit = true } })
    assert.same({ "edit:/D.props:PackageVersion" }, kinds(plan.set_version(p, "2.0.0", { "/A.csproj" })))
  end)

  describe("of an install", function()
    local central_version
    before_each(function()
      central_version = solution.central_version
    end)
    after_each(function()
      solution.central_version = central_version
    end)
    local shared = pkg({
      ["/A.csproj"] = { kind = "central", file = "/D.props", ref_file = "/A.csproj" },
      ["/C.csproj"] = { kind = "override", file = "/C.csproj", ref_file = "/C.csproj" },
    })
    local function versions(steps)
      return vim.tbl_map(function(s)
        return ("%s %s %s"):format(s.kind, s.project or s.file, s.version or "-")
      end, steps)
    end

    it("adds the version to each project without central management", function()
      assert.same({ "add /B.csproj 2.0.0" }, versions(plan.install("Pkg", nil, "2.0.0", { "/B.csproj" })))
    end)

    it("says who else a new central version changes, and can keep the one there", function()
      solution.central_version = function()
        return { file = "/D.props", version = "$(PkgVersion)" }
      end
      local steps = plan.install("Pkg", shared, "2.0.0", { "/B.csproj" })
      assert.same({ "add /B.csproj 2.0.0" }, versions(steps))
      assert.same({ "/A.csproj" }, plan.also_affected(steps, { "/B.csproj" }))

      steps = plan.install("Pkg", shared, "2.0.0", { "/B.csproj" }, true)
      assert.same({ "add /B.csproj -" }, versions(steps))
      assert.same({}, plan.also_affected(steps, { "/B.csproj" }))
      -- The property is already at the version asked for: nothing to change
      steps = plan.install("Pkg", shared, "1.0.0", { "/B.csproj" })
      assert.same({ "add /B.csproj -" }, versions(steps))
      -- An override does not touch the central version
      steps = plan.install("Pkg", shared, "2.0.0", { "/C.csproj" })
      assert.same({ "add /C.csproj 2.0.0" }, versions(steps))
      assert.same({}, plan.also_affected(steps, { "/C.csproj" }))
    end)

    it("edits an imported file once, and the projects, which dotnet refuses to", function()
      solution.central_version = function()
        return { file = "/D.props", version = "1.0.0", edit = true }
      end
      local steps = plan.install("Pkg", nil, "2.0.0", { "/B.csproj", "/E.csproj" })
      assert.same({ "edit /D.props 2.0.0", "reference /B.csproj -", "reference /E.csproj -" }, versions(steps))
    end)
  end)

  it("edits files dotnet will not touch", function()
    local p = pkg({
      ["/A.csproj"] = { kind = "imported", file = "/Directory.Build.props", ref_file = "/Directory.Build.props" },
      ["/B.csproj"] = { kind = "imported", file = "/Directory.Build.props", ref_file = "/Directory.Build.props" },
      ["/C.csproj"] = { kind = "global", file = "/Directory.Packages.props", ref_file = "/Directory.Packages.props" },
      ["/D.csproj"] = {
        kind = "imported_central",
        file = "/Directory.Packages.props",
        ref_file = "/Directory.Build.props",
      },
    })
    local steps = plan.set_version(p, "2.0.0", { "/A.csproj", "/B.csproj", "/C.csproj", "/D.csproj" })
    assert.same({
      "edit:/Directory.Build.props:PackageReference",
      "edit:/Directory.Packages.props:GlobalPackageReference",
      "edit:/Directory.Packages.props:PackageVersion",
    }, kinds(steps))
    assert.is_true(plan.needs_restore(steps))
  end)

  it("removes shared items from the file that declares them", function()
    local p = pkg({
      ["/A.csproj"] = {
        kind = "imported_central",
        file = "/Directory.Packages.props",
        ref_file = "/Directory.Build.props",
      },
      ["/B.csproj"] = { kind = "central", file = "/Directory.Packages.props", ref_file = "/B.csproj" },
    })
    assert.same(
      { "delete:/Directory.Build.props:PackageReference", "remove:/B.csproj" },
      kinds(plan.remove(p, { "/A.csproj", "/B.csproj" }))
    )
  end)

  it("names the projects a shared change also affects", function()
    local p = pkg({
      ["/A.csproj"] = { kind = "imported", file = "/Directory.Build.props", ref_file = "/Directory.Build.props" },
      ["/B.csproj"] = { kind = "imported", file = "/Directory.Build.props", ref_file = "/Directory.Build.props" },
    })
    local steps = plan.set_version(p, "2.0.0", { "/A.csproj" })
    assert.same({ "/B.csproj" }, plan.also_affected(steps, { "/A.csproj" }))
    assert.same(
      {},
      plan.also_affected(plan.set_version(p, "2.0.0", { "/A.csproj", "/B.csproj" }), { "/A.csproj", "/B.csproj" })
    )
  end)
end)
