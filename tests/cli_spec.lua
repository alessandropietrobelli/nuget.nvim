-- `dotnet list package` over many projects, against a fake dotnet that logs when it starts and ends.
local cli = require("nuget.cli")

describe("listing the projects of a folder", function()
  local dir, cmd, target

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    cmd = cli.cmd
    cli.cmd = dir .. "/dotnet"
    vim.fn.writefile({
      "#!/bin/sh",
      'echo start >> "' .. dir .. '/log"',
      "sleep 0.1",
      'echo end >> "' .. dir .. '/log"',
      [[printf '{"projects":[{"path":"%s"}]}' "$2"]],
    }, cli.cmd)
    vim.fn.setfperm(cli.cmd, "rwxr-xr-x")
    target = { kind = "projects", path = dir, name = "x", projects = {} }
    for i = 1, 10 do
      table.insert(target.projects, ("%s/P%d.csproj"):format(dir, i))
    end
  end)

  after_each(function()
    cli.cmd = cmd
    vim.fn.delete(dir, "rf")
  end)

  local function log()
    return vim.fn.filereadable(dir .. "/log") == 1 and vim.fn.readfile(dir .. "/log") or {}
  end

  it("runs a few at once, over every report, and lists them all", function()
    local reports = {}
    for _, kind in ipairs({ "outdated", "vulnerable" }) do
      cli.list(target, kind, {}, function(report)
        table.insert(reports, report)
      end)
    end
    assert.is_true(vim.wait(10000, function()
      return #reports == 2
    end, 10))
    for _, report in ipairs(reports) do
      assert.equals(10, #report.projects)
      assert.same({}, report.problems)
    end
    local running, most = 0, 0
    for _, line in ipairs(log()) do
      running = running + (line == "start" and 1 or -1)
      most = math.max(most, running)
    end
    assert.is_true(most > 1 and most <= cli.max_lists, most .. " at once")
  end)

  it("starts no more of them once killed, and leaves room for the next", function()
    local called = false
    local job = cli.list(target, "plain", {}, function()
      called = true
    end)
    job.kill()
    local report
    cli.list({ kind = "projects", path = dir, name = "x", projects = { dir .. "/P1.csproj" } }, "plain", {}, function(r)
      report = r
    end)
    assert.is_true(vim.wait(5000, function()
      return report ~= nil
    end, 10))
    vim.wait(300)
    assert.is_false(called)
    local starts = #vim.tbl_filter(function(line)
      return line == "start"
    end, log())
    assert.is_true(starts <= cli.max_lists + 1, starts .. " started")
  end)
end)
