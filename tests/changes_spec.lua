local changes = require("nuget.changes")
local fast = require("nuget.fast")

describe("release notes", function()
  it("knows a GitHub repository however it is written", function()
    local repo = "https://github.com/serilog/serilog"
    for _, url in ipairs({
      "https://github.com/serilog/serilog",
      "https://www.github.com/serilog/serilog.git",
      "http://GitHub.com/serilog/serilog/tree/main",
      "git://github.com/serilog/serilog.git",
      "git+https://github.com/serilog/serilog.git",
      "ssh://git@github.com/serilog/serilog.git",
      "git@github.com:serilog/serilog.git",
    }) do
      assert.equals(repo, changes.github_repo(url), url)
    end
    for _, url in ipairs({
      "https://gitlab.com/a/b",
      "https://notgithub.com/a/b",
      "https://example.com/github.com/a/b",
      "https://github.com/serilog",
      "",
    }) do
      assert.is_nil(changes.github_repo(url), url)
    end
    assert.is_nil(changes.github_repo(nil))
  end)

  it("reads the notes and the repository of a nuspec", function()
    local nuspec = changes.parse_nuspec([[
      <projectUrl>https://example.com</projectUrl>
      <releaseNotes>Faster &amp; smaller</releaseNotes>
      <repository type="git" url="https://github.com/a/b.git" commit="123" />]])
    assert.same({ notes = "Faster & smaller", repository = "https://github.com/a/b" }, nuspec)
    -- The project site stands in for a repository
    assert.equals(
      "https://github.com/a/c",
      changes.parse_nuspec("<projectUrl>https://github.com/a/c</projectUrl>").repository
    )
    assert.same({}, changes.parse_nuspec("<releaseNotes> </releaseNotes>"))
  end)

  it("finds the tag of a version, preferring the one named after the package", function()
    assert.equals("v1.2.3", changes.find_tag({ "v1.2.2", "v1.2.3", "v1.2.30" }, "A.B", "1.2.3"))
    assert.equals("1.2", changes.find_tag({ "1.2" }, "A.B", "1.2.0"))
    assert.equals("release-1.2.3", changes.find_tag({ "release-1.2.3" }, "A.B", "1.2.3"))
    assert.equals("A.B_1.2.3", changes.find_tag({ "v1.2.3", "A.B_1.2.3", "A.C_1.2.3" }, "a.b", "1.2.3"))
    assert.equals("v1.2.3-rc.1", changes.find_tag({ "v1.2.3", "v1.2.3-rc.1" }, "A.B", "1.2.3-rc.1"))
    -- A moving major tag, another package's, a prerelease of the version
    assert.is_nil(changes.find_tag({ "v1", "core-1.0.0", "v1.0.0-rc.1" }, "A.B", "1.0.0"))
  end)
end)

describe("fetching release notes", function()
  local system, calls, nuspec, tags

  before_each(function()
    system = vim.system
    calls = {}
    changes.clear_cache()
    nuspec = { status = "200", body = '<repository url="https://github.com/a/b" />' }
    tags = { code = 0, stdout = "1\trefs/tags/v1.0.0\n2\trefs/tags/v2.0.0\n" }
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(cmd, _, on_exit)
      table.insert(calls, cmd[1] .. " " .. cmd[#cmd])
      local result = cmd[1] == "git" and tags or { code = 0, stdout = nuspec.body .. "\n" .. nuspec.status }
      vim.defer_fn(function()
        on_exit(result)
      end, 10)
      return {}
    end
  end)

  after_each(function()
    vim.system = system
    changes.clear_cache()
  end)

  local function fetch(from, to)
    local out
    changes.fetch("My.Package", from, to or "2.0.0", function(found, failed)
      out = { found = found, failed = failed }
    end)
    assert.is_true(vim.wait(1000, function()
      return out ~= nil
    end, 5))
    return out.found, out.failed
  end

  it("links the releases and the comparison, and asks once", function()
    local expected = {
      notes_url = "https://github.com/a/b/releases",
      compare_url = "https://github.com/a/b/compare/v1.0.0...v2.0.0",
    }
    assert.same(expected, (fetch("1.0.0")))
    assert.same({
      "curl " .. fast.flat_container .. "my.package/2.0.0/my.package.nuspec",
      "git https://github.com/a/b",
    }, calls)
    assert.same(expected, (fetch("1.0.0")))
    assert.same(expected, changes.cached("My.Package", "1.0.0", "2.0.0"))
    assert.equals(2, #calls)
  end)

  it("compares nothing without both tags, or without knowing the installed version", function()
    assert.is_nil(fetch("1.5.0").compare_url)
    calls = {}
    assert.is_nil(fetch(nil).compare_url)
    assert.equals(1, #calls)
  end)

  it("prefers the link the notes consist of, but not one inside longer notes", function()
    nuspec.body = "<releaseNotes>See https://example.com/changes.</releaseNotes>" .. nuspec.body
    assert.equals("https://example.com/changes", fetch(nil).notes_url)
    changes.clear_cache()
    nuspec.body = "<releaseNotes>Fixes:\n- a crash (https://github.com/a/b/issues/1)</releaseNotes>"
      .. '<repository url="https://github.com/a/b" />'
    assert.equals("https://github.com/a/b/releases", fetch(nil).notes_url)
  end)

  it("links the notes on nuget.org when there is no GitHub repository", function()
    nuspec.body = "<releaseNotes>Faster</releaseNotes>"
    assert.equals("https://www.nuget.org/packages/My.Package/2.0.0#releasenotes-body-tab", fetch("1.0.0").notes_url)
  end)

  it("remembers a package nuget.org does not have, and asks again after a failure", function()
    nuspec.status = "404"
    local found, failed = fetch("1.0.0")
    assert.same({}, found)
    assert.is_false(failed)
    fetch("1.0.0")
    assert.equals(1, #calls)

    changes.clear_cache()
    nuspec.status, calls = "503", {}
    found, failed = fetch("1.0.0")
    assert.is_nil(found)
    assert.is_true(failed)
    fetch("1.0.0")
    assert.equals(2, #calls)
  end)

  it("keeps the notes when the tags cannot be read, and asks for them again", function()
    tags = { code = 128, stdout = "" }
    local found, failed = fetch("1.0.0")
    assert.same({ notes_url = "https://github.com/a/b/releases" }, found)
    assert.is_true(failed)
    tags = { code = 0, stdout = "1\trefs/tags/v1.0.0\n2\trefs/tags/v2.0.0\n" }
    assert.is_not_nil(fetch("1.0.0").compare_url)
  end)
end)
