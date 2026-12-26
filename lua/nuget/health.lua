local M = {}

--- Say of each feed whether it answers the quick checks, and why not. Names only: a feed's URL
--- may say who its owner is, and this report gets pasted into issues.
---@param config NugetConfig
function M.check_feeds(config)
  local health = vim.health
  local feeds = require("nuget.feeds")
  if vim.fn.executable("curl") ~= 1 or not (config.fast or config.details.fetch) then
    return
  end
  feeds.clear_cache()
  local list, broken = feeds.list(vim.fn.getcwd(), config.sources)
  if broken then
    return health.warn("Could not read " .. vim.fn.fnamemodify(broken, ":~:.") .. ": no feed is asked directly", {
      "Updates still come from `dotnet list package --outdated`",
    })
  end
  local why, pending = {}, 0
  for i, feed in ipairs(list) do
    if feed.remote and not feed.nuget_org then
      pending = pending + 1
      feeds.probe(feed, function(reason)
        why[i] = reason or false
        pending = pending - 1
      end)
    end
  end
  vim.wait(25000, function()
    return pending == 0
  end, 20)
  for i, feed in ipairs(list) do
    if feed.nuget_org then
      health.ok("Feed " .. feed.name .. ": asked directly")
    elseif not feed.remote then
      health.info("Feed " .. feed.name .. ": a folder, read by dotnet only")
    elseif why[i] == false then
      health.ok("Feed " .. feed.name .. ": asked directly")
    else
      health.warn(("Feed %s is not asked directly: %s"):format(feed.name, why[i] or "it did not answer in time"), {
        "Its packages show no details, and their updates come from `dotnet list package --outdated`",
      })
    end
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

  M.check_feeds(config)

  local sln = require("nuget.solution")
  local solutions = sln.find_solutions(vim.fn.getcwd())
  if #solutions > 0 then
    health.ok("Solution: " .. table.concat(
      vim.tbl_map(function(p)
        return vim.fn.fnamemodify(p, ":~:.")
      end, solutions),
      ", "
    ))
  else
    local projects = sln.find_projects(vim.fn.getcwd())
    if #projects > 0 then
      health.ok(("No solution; %d project(s) below the current directory"):format(#projects))
    else
      health.info("No solution or project below the current directory")
    end
  end
end

return M
