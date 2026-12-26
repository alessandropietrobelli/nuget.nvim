local M = {}

--- Say of each feed whether it is asked directly, for what, and why not. Labels only: a feed's
--- URL may hold a key or say who its owner is, and this report gets pasted into issues.
---@param config NugetConfig
---@param projects string[]? projects whose folders may have a nuget.config of their own
function M.check_feeds(config, projects)
  local health = vim.health
  local feeds = require("nuget.feeds")
  if vim.fn.executable("curl") ~= 1 or not (config.fast or config.details.fetch) then
    return
  end
  feeds.clear_cache()
  local cwd = vim.fn.getcwd()
  local list, broken = feeds.list(cwd, config.sources)
  local files = { broken }
  for _, path in ipairs(projects or {}) do
    local _, file = feeds.list(vim.fs.dirname(path), config.sources)
    if file and not vim.tbl_contains(files, file) then
      table.insert(files, file)
    end
  end
  for _, file in ipairs(files) do
    health.warn(
      ("Could not read %s: the feeds are not asked about the packages below it"):format(
        vim.fn.fnamemodify(file, ":~:.")
      )
    )
  end
  if broken then
    return
  end

  local no_updates = require("nuget.fast").why_disabled(config)
  local asked = "asked directly"
  if no_updates then
    asked = "asked directly for details only: the quick checks are off, because " .. no_updates
  elseif not config.details.fetch then
    asked = "asked directly for updates only (details.fetch = false)"
  end
  local answers, pending = {}, 0
  for i, feed in ipairs(list) do
    if feed.remote and not feed.nuget_org then
      pending = pending + 1
      feeds.probe(feed, cwd, config.sources, function(why, no_details)
        answers[i] = { why = why, no_details = no_details }
        pending = pending - 1
      end)
    end
  end
  vim.wait(25000, function()
    return pending == 0
  end, 20)

  local advice = config.verify.outdated and "Its updates come from `dotnet list package --outdated`"
    or "Turn on `verify.outdated` to see the updates of its packages"
  local inline = config.inline.enabled or require("nuget.inline").is_enabled()
  local own = {}
  for _, feed in ipairs((feeds.list(cwd, config.sources, true))) do
    own[feed.name:lower()] = feed
  end
  for i, feed in ipairs(list) do
    local name, answer = "Feed " .. feed.label, answers[i]
    if feed.nuget_org then
      health.ok(name .. ": " .. asked)
    elseif feed.problem then
      health.warn(name .. " is not asked directly: " .. feed.problem, { advice })
    elseif not feed.remote then
      health.info(name .. ": a folder, read by dotnet only")
    elseif not answer or answer.why then
      health.warn(
        ("%s is not asked directly: %s"):format(name, answer and answer.why or "it did not answer in time"),
        { "Its packages show no details", advice }
      )
    else
      health.ok(name .. ": " .. asked)
      if answer.no_details then
        health.info(("%s: no details or deprecations, %s"):format(name, answer.no_details))
      end
      local same = own[feed.name:lower()]
      if inline and feed.auth and not (same and same.auth == feed.auth) then
        health.info(
          name .. ": no credentials for project files, which only use your own NuGet.Config, for the feeds it lists"
        )
      end
    end
  end
  if #list > 1 and not feeds.config(cwd).mapping then
    health.info("Several feeds and no packageSourceMapping: a package is asked about once it has been restored")
  end
end

function M.check()
  local health = vim.health
  local config = require("nuget").config
  local cli = require("nuget.cli")

  health.start("nuget.nvim")

  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim " .. tostring(vim.version()))
  else
    health.error("Neovim 0.10+ is required")
  end

  if vim.fn.executable(cli.cmd) ~= 1 then
    health.error("dotnet not found on PATH", { "Install the .NET SDK 8.0.200 or later" })
  else
    local result = vim.system({ cli.cmd, "--version" }, { text = true }):wait(10000)
    local version = vim.trim(result.stdout or "")
    local major, minor, patch = version:match("^(%d+)%.(%d+)%.(%d+)")
    major, minor, patch = tonumber(major), tonumber(minor), tonumber(patch)
    -- `dotnet package search` arrived in 8.0.200; JSON output of `dotnet list package` in 7.0.200
    if major and (major > 8 or (major == 8 and (minor > 0 or patch >= 200))) then
      health.ok("dotnet SDK " .. version)
    elseif major then
      health.error("dotnet SDK " .. version .. " is too old", { "Searching needs the .NET SDK 8.0.200 or later" })
    else
      health.warn("Could not read the dotnet SDK version: " .. version)
    end
  end

  if not config.details.fetch then
    health.info("Package details are disabled (details.fetch = false)")
  elseif vim.fn.executable("curl") == 1 then
    health.ok("curl found: package details are fetched from the feeds")
  else
    health.warn("curl not found: the details pane will not show descriptions, licenses, dependencies or release notes")
  end
  if config.details.fetch then
    if vim.fn.executable("git") == 1 then
      health.ok("git found: versions can be compared on GitHub")
    else
      health.info("git not found: the details link the release notes, but no comparison between versions")
    end
  end

  if not config.inline.enabled then
    health.info("Versions in project files are off (inline.enabled = false)")
  else
    local why = require("nuget.fast").why_disabled(config)
    if why then
      health.warn("Versions in project files are on, but the feeds cannot be asked: " .. why, {
        "They need curl, `fast = true`, and nuget.org among the sources",
      })
    else
      health.ok("Versions in project files are on")
    end
  end

  local sln = require("nuget.solution")
  local projects = sln.find_projects(vim.fn.getcwd())
  M.check_feeds(config, projects)

  local solutions = sln.find_solutions(vim.fn.getcwd())
  if #solutions > 0 then
    health.ok("Solution: " .. table.concat(
      vim.tbl_map(function(p)
        return vim.fn.fnamemodify(p, ":~:.")
      end, solutions),
      ", "
    ))
  else
    if #projects > 0 then
      health.ok(("No solution; %d project(s) below the current directory"):format(#projects))
    else
      health.info("No solution or project below the current directory")
    end
  end
end

return M
