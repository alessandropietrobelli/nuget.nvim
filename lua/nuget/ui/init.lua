-- The package manager window: state, rendering, keymaps and actions.
local changes = require("nuget.changes")
local checklist = require("nuget.ui.checklist")
local cli = require("nuget.cli")
local fast = require("nuget.fast")
local feeds = require("nuget.feeds")
local layout = require("nuget.ui.layout")
local model = require("nuget.model")
local plan = require("nuget.plan")
local registry = require("nuget.registry")
local semver = require("nuget.semver")
local solution = require("nuget.solution")
local view = require("nuget.ui.view")
local xml = require("nuget.xml")

local M = {}

local TABS = { "browse", "installed", "updates", "consolidate" }
local TAB_TITLES = { browse = "Browse", installed = "Installed", updates = "Updates", consolidate = "Consolidate" }
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---@class NugetSearchState
---@field query string
---@field results NugetSearchResult[]
---@field loading boolean
---@field more boolean
---@field skip integer
---@field job NugetJob?

---@class NugetUiState
---@field config table
---@field target NugetTarget
---@field layout NugetLayout
---@field model NugetModel
---@field tab string
---@field loading table<string, boolean>
---@field jobs NugetJob[]
---@field cancels {cancel: fun()}[] network work stopped with the jobs
---@field filters table<string, string>
---@field marks table<string, true>
---@field search NugetSearchState
---@field prerelease boolean
---@field max_bump NugetBump the biggest update `U` makes
---@field fetching boolean? `U` is fetching versions before it asks
---@field rows NugetLine[]
---@field meta NugetMetadata?
---@field meta_key string?
---@field changes NugetChanges? links to what the update of the selected package changes
---@field changes_key string?
---@field changes_request table? the latest wait or request for them
---@field changes_state "loading"|"failed"|nil
---@field changes_why string? why the release notes were not looked up
---@field meta_why string? why there is no metadata
---@field busy string?
---@field restore_id string?
---@field hint_project string?
---@field augroup integer
---@field timer uv.uv_timer_t?
---@field debounce uv.uv_timer_t?
---@field problems_seen table<string, true>
local S

--- What the operation under way is doing, nil without one. Not part of `S`: an operation goes on
--- to its end when the window closes, and a window opened meanwhile has to know about it.
---@type string?
local running

local uv = vim.uv or vim.loop

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "NuGet" })
end

local function is_open()
  return S ~= nil and layout.is_valid(S.layout)
end

--- Warn about problems once per session. A failing feed reports a different URL (with the query
--- in it) on every search, so its problems are keyed by the source name alone.
local function report_problems(problems)
  for _, p in ipairs(problems or {}) do
    local source = p:match("^([^:]+): Failed to retrieve")
    local key = source or p
    if not S.problems_seen[key] then
      S.problems_seen[key] = true
      notify(
        source and (source .. ": the feed could not be searched (credentials or network?)") or p,
        vim.log.levels.WARN
      )
    end
  end
end

--- Still waiting for a first answer about newer versions.
local function checking_updates()
  return S.loading.fast_latest or (S.loading.outdated and not S.model.loaded.fast_latest)
end

--- `vim.ui.select` for this window: a choice made after it closed is dropped.
---@param items any[]
---@param opts table
---@param cb fun(choice: any)
local function choose(items, opts, cb)
  local state = S
  vim.ui.select(items, opts, function(choice)
    if choice ~= nil and S == state then
      cb(choice)
    end
  end)
end

local function any_activity()
  return running ~= nil or S.search.loading or next(S.loading) ~= nil
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

local function spinner()
  return SPINNER[math.floor(uv.hrtime() / 1e8) % #SPINNER + 1]
end

local BUMP_ORDER = { "major", "minor", "patch" }

--- `updates.max_bump` as configured, or "major" with a warning when it is not a known value.
---@param value any
---@return NugetBump
local function valid_max_bump(value)
  if value == nil or vim.tbl_contains(BUMP_ORDER, value) then
    return value or "major"
  end
  vim.notify(
    ('updates.max_bump must be "major", "minor" or "patch", not %s: using "major"'):format(vim.inspect(value)),
    vim.log.levels.WARN,
    { title = "NuGet" }
  )
  return "major"
end

--- How the limit reads in the hints and messages: "≤ minor", nothing for "major".
local function limit_label()
  return S.max_bump ~= "major" and ("≤ " .. S.max_bump) or nil
end

local HINTS = {
  browse = "/ search · ⏎ install · v version · ] more · o nuget.org · p prerelease · ? help · q close",
  installed = "/ filter · ⏎ actions · u update · v version · i add to projects · d remove · ? help · q close",
  updates = "␣ mark · u update · U update marked/all%s · b limit · v version · p prerelease"
    .. " · ? help · q close",
  consolidate = "⏎ consolidate · v pick version · / filter · ? help · q close",
}

local function render_header()
  local width = vim.api.nvim_win_get_width(S.layout.header.win)
  local b = view.builder()
  local m = S.model
  local counts = {
    browse = nil,
    installed = m.loaded.plain and #model.installed(m) or nil,
    updates = (m.loaded.outdated or m.loaded.fast_latest) and #model.updates(m) or nil,
    consolidate = m.loaded.plain and #model.inconsistent(m) or nil,
  }
  local chunks = { { " 󰏖 NuGet ", "NugetTitle" } }
  for i, tab in ipairs(TABS) do
    local count = counts[tab]
    local label = (" %d %s"):format(i, TAB_TITLES[tab])
    if count then
      label = label .. " " .. count
    elseif tab == "updates" and checking_updates() then
      label = label .. " " .. spinner()
    end
    label = label .. " "
    table.insert(
      chunks,
      { tab == S.tab and ("[" .. vim.trim(label) .. "]") or label, tab == S.tab and "NugetTabActive" or "NugetTab" }
    )
    table.insert(chunks, { " " })
  end

  local status
  if running then
    status = { spinner() .. " " .. running, "NugetBusy" }
  elseif S.loading.plain then
    status = { spinner() .. " loading packages", "NugetBusy" }
  elseif next(S.loading) then
    local what = {}
    if checking_updates() then
      table.insert(what, "updates")
    end
    if S.loading.fast_vulnerable or S.loading.vulnerable then
      table.insert(what, "vulnerabilities")
    end
    if S.loading.fast_deprecated or S.loading.deprecated then
      table.insert(what, "deprecations")
    end
    if #what > 0 then
      status = { spinner() .. " checking " .. table.concat(what, ", "), "NugetBusy" }
    else
      -- Only the dotnet report is left: it adds the feeds that cannot be asked directly
      -- and confirms the rest
      status = { spinner() .. " verifying versions with dotnet", "NugetMuted" }
    end
  end
  local used = 0
  for _, c in ipairs(chunks) do
    used = used + vim.fn.strdisplaywidth(c[1])
  end
  -- The status gets what is left between the tabs and the solution name, cut to fit
  local fixed = vim.fn.strdisplaywidth(S.target.name .. (S.prerelease and "  +prerelease" or "") .. " ")
  if status then
    local room = width - used - fixed - 3
    if room < 8 then
      status = nil
    elseif vim.fn.strdisplaywidth(status[1]) > room then
      status[1] = view.fit(status[1], room)
    end
  end
  local right = (status and (status[1] .. "  ") or "")
    .. S.target.name
    .. (S.prerelease and "  +prerelease" or "")
    .. " "
  table.insert(chunks, { string.rep(" ", math.max(width - used - vim.fn.strdisplaywidth(right), 1)) })
  if status then
    table.insert(chunks, { status[1] .. "  ", status[2] })
  end
  table.insert(chunks, { S.target.name, "NugetMuted" })
  if S.prerelease then
    table.insert(chunks, { "  +prerelease", "NugetUpdate" })
  end
  b:add(chunks)
  local hint = HINTS[S.tab]
  if S.tab == "updates" then
    local limit = limit_label()
    hint = hint:format(limit and (" (" .. limit .. ")") or "")
  end
  b:add({ { " " .. hint, "NugetMuted" } })
  layout.set(S.layout.header.buf, b.lines)
end

local function current_item()
  local row = vim.api.nvim_win_get_cursor(S.layout.list.win)[1]
  local line = S.rows[row]
  return line and line.item
end

--- The installed package with a newer version an item stands for, if it is one.
---@param item table?
---@return NugetPackage?
local function updatable(item)
  local pkg = item and (item.kind == "search" and S.model.packages[item.result.id:lower()] or item.package)
  return pkg and model.is_direct(pkg) and model.has_update(pkg) and pkg or nil
end

--- The folder whose nuget.config says where an installed package comes from: that of the first
--- project using it, or else of what the window shows.
---@param pkg NugetPackage?
---@return string
local function folder_of(pkg)
  local projects = pkg and vim.tbl_keys(next(pkg.projects) and pkg.projects or pkg.transitive) or {}
  table.sort(projects)
  local path = projects[1] or S.target.path or (S.target.projects or {})[1]
  return path and vim.fs.dirname(path) or vim.fn.getcwd()
end

--- The feed to ask about an installed package; nil when it cannot be told.
---@param pkg NugetPackage
---@return NugetFeed? feed, NugetNoFeed? why
local function feed_of(pkg)
  return feeds.of(pkg.id, folder_of(pkg), S.config.sources)
end

--- The feed to ask about the package of a line. A search result names the feed it was found on.
---@param item table?
---@return NugetFeed? feed, NugetNoFeed? why
local function item_feed(item)
  if not item then
    return nil, "unknown"
  elseif item.kind ~= "search" then
    return feed_of(item.package)
  end
  local folder = folder_of(nil)
  local named = feeds.named(item.result.source or "", folder, S.config.sources)
  if named then
    return named
  end
  return feeds.of(item.result.id, folder, S.config.sources)
end

local render_details

--- Look up what the update of the selected package changes, once the cursor rests on it: moving
--- through the list should not start a request and a git process per package.
---@param item table?
local function load_changes(item)
  local pkg = S.config.details.fetch and updatable(item) or nil
  local from, to = pkg and model.update_base(pkg), pkg and pkg.latest
  local key = pkg and ("%s@%s...%s"):format(pkg.id, from or "", to):lower() or nil
  if key == S.changes_key then
    return
  end
  S.changes_key = key
  S.changes = pkg and changes.cached(pkg.id, from, to, (feed_of(pkg))) or nil
  S.changes_why = nil
  S.changes_state = pkg and not S.changes and "loading" or nil
  if not S.changes_state then
    return
  end
  -- Not the key: the cursor may have left and come back, and the wait starts again then
  local request = {}
  S.changes_request = request
  local function current()
    return is_open() and S.changes_key == key and S.changes_request == request
  end
  vim.defer_fn(function()
    if not current() then
      return
    end
    local feed, no_feed = feed_of(pkg)
    changes.fetch(pkg.id, from, to, function(found, failed, why)
      if current() then
        S.changes, S.changes_state = found, failed and "failed" or nil
        S.changes_why = why and feeds.explain(no_feed or why, feed) or nil
        render_details()
      end
    end, feed)
  end, 250)
end

function render_details()
  if not is_open() then
    return
  end
  local item = current_item()
  local id, version = view.detail_version(item)
  local key = id and version and (id .. "@" .. version):lower()
  if key ~= S.meta_key then
    S.meta_key = key
    S.meta, S.meta_why = nil, nil
    if key and S.config.details.fetch then
      local feed, no_feed = item_feed(item)
      registry.fetch(id, version, function(meta, _, why)
        if is_open() and S.meta_key == key then
          S.meta = meta or false
          S.meta_why = why and feeds.explain(no_feed or why, feed) or nil
          render_details()
        end
      end, feed)
    end
  end
  load_changes(item)
  local width = vim.api.nvim_win_get_width(S.layout.details.win) - 1
  local lines = view.details(item, {
    model = S.model,
    icons = S.config.icons,
    meta = S.meta or nil,
    meta_loading = S.meta == nil and key ~= nil and S.config.details.fetch,
    prerelease = S.prerelease,
    changes = S.changes,
    no_details = S.meta_why,
  }, width)
  layout.set(S.layout.details.buf, lines)
end

local function render_list()
  local win = S.layout.list.win
  local width = vim.api.nvim_win_get_width(win)
  local previous = current_item()
  local previous_id = S.restore_id
    or (previous and (previous.kind == "search" and previous.result.id or previous.package.id))
  S.rows = view.list({
    tab = S.tab,
    model = S.model,
    loading = S.loading,
    filter = S.filters[S.tab] or "",
    marks = S.marks,
    search = S.search,
    icons = S.config.icons,
    max_bump = S.max_bump,
    prerelease = S.prerelease,
  }, width)
  layout.set(S.layout.list.buf, S.rows)

  -- Keep the cursor on the same package across re-renders
  local target_row
  if previous_id then
    for i, line in ipairs(S.rows) do
      local item = line.item
      local id = item and (item.kind == "search" and item.result.id or item.package.id)
      if id and id:lower() == previous_id:lower() then
        target_row = i
        break
      end
    end
  end
  local row = target_row or math.min(vim.api.nvim_win_get_cursor(win)[1], #S.rows)
  vim.api.nvim_win_set_cursor(win, { math.max(row, 1), 0 })
  if target_row then
    S.restore_id = nil
  end
end

local function render()
  if not is_open() then
    return
  end
  render_header()
  render_list()
  render_details()
  layout.set_title(S.layout.input.win, S.tab == "browse" and "Search" or "Filter")
end

local function sync_timer()
  if any_activity() and not S.timer then
    S.timer = uv.new_timer()
    S.timer:start(
      100,
      100,
      vim.schedule_wrap(function()
        if is_open() then
          render_header()
        end
      end)
    )
  elseif not any_activity() and S.timer then
    S.timer:stop()
    S.timer:close()
    S.timer = nil
  end
end

---------------------------------------------------------------------------
-- Loading
---------------------------------------------------------------------------

local function kill_jobs()
  for _, job in ipairs(S.jobs) do
    job.kill()
  end
  for _, c in ipairs(S.cancels or {}) do
    c.cancel()
  end
  S.jobs = {}
  S.cancels = {}
end

--- Throttled render, for the many small results of the quick checks.
local pending_render = false
local function render_soon()
  if pending_render then
    return
  end
  pending_render = true
  vim.defer_fn(function()
    pending_render = false
    if is_open() then
      render()
    end
  end, 150)
end

--- Quick checks over the packages of the plain report, each on its feed: latest versions,
--- vulnerabilities of every resolved version (direct and transitive), deprecations.
---@param generation integer
---@param m NugetModel the model being filled
---@param on_complete fun() once all three checks are in
local function quick_checks(generation, m, on_complete)
  local function current()
    return is_open() and S.generation == generation
  end
  local pending = 3
  local function finish_one()
    pending = pending - 1
    if pending == 0 then
      on_complete()
    end
  end
  local direct = model.installed(m)
  local ids = vim.tbl_map(function(pkg)
    return pkg.id
  end, direct)
  local concurrency = S.config.fast_concurrency

  S.loading.fast_latest = true
  table.insert(
    S.cancels,
    fast.latest(ids, {
      prerelease = S.prerelease,
      concurrency = concurrency,
      feed_of = function(id)
        local feed = feed_of(m.packages[id:lower()])
        if not feed then
          m.unchecked = m.unchecked + 1
        end
        return feed
      end,
      on_failed = function(id, err)
        if not current() then
          return
        end
        m.unchecked = m.unchecked + 1
        if err == "failed" then
          local feed = feed_of(m.packages[id:lower()])
          report_problems({ (feed and feed.label or "A feed") .. " could not be reached: r to try again" })
        end
      end,
    }, function(id, latest, versions)
      if current() then
        model.hint_latest(m, id, latest, versions)
        render_soon()
      end
    end, function()
      if current() then
        m.loaded.fast_latest = true
        S.loading.fast_latest = nil
        finish_one()
        sync_timer()
        render()
      end
    end)
  )

  S.loading.fast_vulnerable = true
  fast.advisories(function(db)
    if not current() then
      return
    end
    if db then
      for _, pkg in pairs(m.packages) do
        for _, r in ipairs(model.resolutions(pkg)) do
          model.add_vulnerabilities(m, pkg.id, r.project, fast.vulnerabilities_of(db, pkg.id, r.version), r.version)
        end
      end
      m.loaded.vulnerable = true
    else
      report_problems({ "Could not download the nuget.org vulnerability database" })
    end
    S.loading.fast_vulnerable = nil
    finish_one()
    sync_timer()
    render()
  end)

  -- One request pair per distinct installed version
  local versions = {}
  for _, pkg in ipairs(direct) do
    for _, v in ipairs(model.versions(pkg)) do
      local feed = feed_of(pkg)
      if feed then
        table.insert(versions, { id = pkg.id, version = v, feed = feed })
      end
    end
  end
  S.loading.fast_deprecated = true
  table.insert(
    S.cancels,
    fast.each_limited(versions, concurrency, function(entry, done)
      registry.fetch(entry.id, entry.version, function(meta)
        if current() and meta and meta.deprecation then
          model.set_deprecation(m, entry.id, meta.deprecation)
          render_soon()
        end
        done()
      end, entry.feed)
    end, function()
      if current() then
        m.loaded.deprecated = true
        S.loading.fast_deprecated = nil
        finish_one()
        sync_timer()
        render()
      end
    end)
  )
end

--- (Re)load everything. The package list comes first (with transitive packages, which costs
--- little and lets vulnerabilities be checked everywhere); the quick checks follow it,
--- while the slow dotnet reports run in the background and have the last word.
local function load()
  kill_jobs()
  if S.fetching then
    S.fetching = nil
    notify("The package list was reloaded: press U again")
  end
  solution.clear_cache()
  S.generation = (S.generation or 0) + 1
  local generation = S.generation
  -- An operation is changing the files this would read: it loads the list when it ends
  if running then
    S.loading = { plain = true }
    sync_timer()
    return render()
  end
  -- The new model is filled on the side: until its package list is in, the window keeps
  -- showing the previous one instead of going blank for the seconds a reload takes
  local fresh = model.new()
  S.stale = true
  local fast_ok = fast.enabled(S.config)
  -- Without the quick checks, the dotnet reports are the only source
  local verify = vim.tbl_extend("force", {}, S.config.verify)
  if not fast_ok then
    verify = { outdated = true, vulnerable = true, deprecated = true }
  end
  S.loading = { plain = true }
  for kind, on in pairs(verify) do
    if on then
      S.loading[kind] = true
    end
  end
  sync_timer()
  render()
  local opts = { prerelease = S.prerelease, sources = S.config.sources }
  local function done(kind, then_fn)
    return function(report)
      if not is_open() or S.generation ~= generation then
        return
      end
      model.apply(fresh, kind == "plain" and "transitive" or kind, report)
      if kind == "plain" then
        fresh.loaded.plain = true
      end
      S.loading[kind] = nil
      report_problems(report.problems)
      if then_fn then
        then_fn()
      end
      sync_timer()
      render()
    end
  end
  -- The dotnet reports start only once the package list is in: running them alongside it
  -- slows the list down tenfold on a large solution, and the list is what fills the window.
  table.insert(
    S.jobs,
    cli.list(
      S.target,
      "transitive",
      opts,
      done("plain", function()
        local function show()
          S.model, S.stale = fresh, false
        end
        -- The first list is shown at once, and the quick checks fill it in. A reload waits for
        -- them, so that the new model knows as much as the one on screen: the Updates tab would
        -- empty for a moment and lose the cursor
        local first = not S.model.loaded.plain
        if first or not fast_ok then
          show()
        end
        if fast_ok then
          quick_checks(generation, fresh, function()
            show()
            render()
          end)
        end
        for _, kind in ipairs({ "outdated", "vulnerable", "deprecated" }) do
          if verify[kind] then
            table.insert(S.jobs, cli.list(S.target, kind, opts, done(kind)))
          end
        end
      end)
    )
  )
end

local function search(append)
  local query = vim.trim(S.search.query)
  if S.search.job then
    S.search.job.kill()
    S.search.job = nil
  end
  if not append then
    S.search.results = {}
    S.search.skip = 0
    S.search.more = false
  end
  if query == "" then
    S.search.loading = false
    sync_timer()
    render()
    return
  end
  S.search.loading = true
  sync_timer()
  render()
  local take = S.config.search.take
  S.search.job = cli.search(query, {
    take = take,
    skip = S.search.skip,
    prerelease = S.prerelease,
    sources = S.config.sources,
    cwd = vim.fs.dirname(S.target.path),
  }, function(results, problems)
    if not is_open() then
      return
    end
    S.search.job = nil
    S.search.loading = false
    vim.list_extend(S.search.results, results)
    S.search.skip = S.search.skip + take
    S.search.more = #results >= take
    report_problems(problems)
    sync_timer()
    render()
  end)
end

---------------------------------------------------------------------------
-- Operations
---------------------------------------------------------------------------

---@class NugetOp
---@field label string
---@field run fun(cb: fun(ok: boolean, message: string))

--- Run write operations one at a time, then reload. They go on when the window closes: stopping
--- half way would leave some projects changed and others not.
---@param ops NugetOp[]
---@param summary string
local function run_ops(ops, summary)
  if #ops == 0 then
    return
  elseif running then
    return notify("Wait for the current operation to finish", vim.log.levels.WARN)
  end
  local failures = {}
  local target = S.target.path
  local i = 0
  local function step()
    i = i + 1
    local op = ops[i]
    if not op then
      running = nil
      -- dotnet rewrote project and props files: buffers showing them should show the new text
      pcall(vim.cmd.checktime)
      -- Tell whoever shows those files (a solution explorer, say) to read them again
      if #failures < #ops then
        pcall(vim.api.nvim_exec_autocmds, "User", {
          pattern = "NugetPackagesChanged",
          modeline = false,
          data = { target = target },
        })
      end
      if #failures == 0 then
        notify(summary)
      else
        notify(table.concat(failures, "\n"), vim.log.levels.ERROR)
      end
      if is_open() then
        load()
      end
      return
    end
    running = #ops > 1 and ("%s (%d/%d)"):format(op.label, i, #ops) or op.label
    if is_open() then
      sync_timer()
      render_header()
    end
    op.run(function(ok, message)
      if not ok then
        table.insert(failures, op.label .. ": " .. message)
      end
      step()
    end)
  end
  step()
end

local function busy_guard()
  if running or S.fetching then
    notify("Wait for the current operation to finish", vim.log.levels.WARN)
    return true
  end
  -- During a reload the list still shows the previous state; acting on it could use stale versions
  if S.stale and S.model.loaded.plain then
    notify("Wait for the package list to reload", vim.log.levels.WARN)
    return true
  end
  return false
end

--- Edit a file in place (what `dotnet add` / `remove` refuse to do).
---@param step NugetStep
---@param cb fun(ok: boolean, message: string)
local function edit_file(step, cb)
  local text = xml.read(step.file)
  if not text then
    return cb(false, "cannot read " .. step.file)
  end
  local new, err
  if step.kind == "edit" then
    new, err = xml.set_version(text, step.tag, step.id, step.attr, step.version)
  elseif step.kind == "reference" then
    new, err = xml.add_reference(text, step.id)
  else
    new, err = xml.remove(text, step.tag, step.id)
  end
  if not new then
    return cb(false, err)
  end
  local ok, werr = xml.write(step.file, new)
  cb(ok, ok and "" or tostring(werr))
end

--- Operations for planned steps, plus a restore when a shared file was edited by hand, so the
--- reload that follows sees the new versions.
---@param steps NugetStep[]
---@return NugetOp[]
local function step_ops(steps)
  local ops = {}
  for _, step in ipairs(steps) do
    table.insert(ops, {
      label = step.label,
      run = function(cb)
        if step.kind == "add" then
          cli.add(step.project, step.id, step.version, cb)
        elseif step.kind == "remove" then
          cli.remove(step.project, step.id, cb)
        else
          edit_file(step, cb)
        end
      end,
    })
  end
  if plan.needs_restore(steps) then
    local paths = S.target.kind == "solution" and { S.target.path } or S.target.projects or {}
    for _, path in ipairs(paths) do
      table.insert(ops, {
        label = "Restoring " .. vim.fn.fnamemodify(path, ":t"),
        run = function(cb)
          cli.restore(path, cb)
        end,
      })
    end
  end
  return ops
end

---@param paths string[]
---@return string
local function project_names(paths)
  local names = vim.tbl_map(solution.project_name, paths)
  return #names > 6 and (table.concat(vim.list_slice(names, 1, 6), ", ") .. (", and %d more"):format(#names - 6))
    or table.concat(names, ", ")
end

--- Run the steps, asking first when they change projects that were not picked: a version in
--- Directory.Build.props or Directory.Packages.props applies to every project using it.
---@param steps NugetStep[]
---@param picked string[]
---@param summary string
local function run_steps(steps, picked, summary)
  if #steps == 0 then
    return
  end
  local also = plan.also_affected(steps, picked)
  if #also == 0 then
    return run_ops(step_ops(steps), summary)
  end
  local shown = project_names(also)
  local yes = "Change all of them"
  choose({ yes, "Cancel" }, {
    prompt = ("The version is shared: this also changes %s"):format(shown),
  }, function(choice)
    if choice == yes then
      run_ops(step_ops(steps), summary)
    end
  end)
end

--- Ask before replacing versions that are there on purpose: a pin, a range, a floating version, or
--- one per target framework, which `dotnet add` sets for all of them. `cb` gets the projects to
--- change: all of them, or those with a plain version.
---@param pkg NugetPackage
---@param version string
---@param projects string[]
---@param only "frameworks"? to ask about nothing else
---@param cb fun(projects: string[])
local function confirm_held(pkg, version, projects, only, cb)
  local plain, held, frameworks = {}, {}, false
  for _, path in ipairs(projects) do
    local why = model.held(pkg.projects[path])
    if why and (not only or why == only) then
      frameworks = frameworks or why == "frameworks"
      table.insert(held, ("%s in %s"):format(model.describe(pkg.projects[path], true), solution.project_name(path)))
    else
      table.insert(plain, path)
    end
  end
  if #held == 0 then
    return cb(projects)
  end
  local shown = #held > 4 and (table.concat(vim.list_slice(held, 1, 4), "; ") .. ("; and %d more"):format(#held - 4))
    or table.concat(held, "; ")
  local all = ("Replace with %s%s"):format(version, frameworks and " in every framework" or "")
  local rest = #plain > 0 and "Leave as is, change only the other projects" or nil
  choose(vim.list_extend({ all }, { rest or "Cancel", rest and "Cancel" }), {
    prompt = ("%s is %s"):format(pkg.id, shown),
  }, function(choice)
    if choice == all then
      cb(projects)
    elseif choice == rest then
      cb(plain)
    end
  end)
end

local function versions_of(id, cb)
  local state = S
  notify("Fetching versions of " .. id .. "…")
  cli.versions(
    id,
    { prerelease = S.prerelease, sources = S.config.sources, cwd = vim.fs.dirname(S.target.path) },
    function(versions, problems)
      if S ~= state then
        return
      end
      report_problems(problems)
      if #versions == 0 then
        notify("No versions found for " .. id, vim.log.levels.WARN)
        return
      end
      cb(versions)
    end
  )
end

--- Ask for a version of `id`; installed and latest ones are labelled.
local function pick_version(id, cb)
  versions_of(id, function(versions)
    local pkg = S.model.packages[id:lower()]
    local installed = pkg and model.versions(pkg) or {}
    local latest = semver.max(versions, S.prerelease)
    -- The safe choice next to a major update: the highest on the same major
    local base = pkg and model.update_base(pkg)
    local same_major = base
      and semver.bump(base, latest or "") == "major"
      and semver.highest_within(versions, base, "minor", S.prerelease)
    choose(versions, {
      prompt = id .. " version",
      format_item = function(v)
        local tags = {}
        if v == latest then
          table.insert(tags, "latest")
        end
        if v == same_major then
          table.insert(tags, "same major")
        end
        if vim.tbl_contains(installed, v) then
          table.insert(tags, "installed")
        end
        if semver.is_prerelease(v) then
          table.insert(tags, "prerelease")
        end
        return #tags > 0 and (v .. "  (" .. table.concat(tags, ", ") .. ")") or v
      end,
    }, function(choice)
      if choice then
        cb(choice)
      end
    end)
  end)
end

local function pick_projects(title, preselect, current, cb)
  local state = S
  local items = {}
  for _, path in ipairs(S.model.projects) do
    table.insert(items, {
      label = solution.project_name(path),
      detail = current and current[path] or nil,
      checked = preselect[path] == true,
      value = path,
    })
  end
  if #items == 0 then
    notify("No projects found", vim.log.levels.WARN)
    return
  end
  checklist.open(title, items, function(values)
    if values and #values > 0 and S == state then
      cb(values)
    end
  end, { border = S.config.window.border })
end

local function install(id, version)
  local pkg = S.model.packages[id:lower()]
  local current, preselect = {}, {}
  if pkg then
    for path, ref in pairs(pkg.projects) do
      current[path] = model.describe(ref)
    end
    -- A vulnerable transitive package is fixed in the projects that pull it in
    for path in pairs(pkg.transitive) do
      preselect[path] = true
      current[path] = (current[path] or pkg.transitive[path]) .. " transitive"
    end
  end
  if S.hint_project then
    preselect[S.hint_project] = true
  end
  pick_projects(("Install %s %s"):format(id, version), preselect, current, function(projects)
    local function run(steps, installed, note)
      S.restore_id = id
      local where = ("%d project%s"):format(#projects, #projects == 1 and "" or "s")
      run_ops(step_ops(steps), ("Installed %s %s in %s%s"):format(id, installed, where, note or ""))
    end
    local steps = plan.install(id, pkg, version, projects)
    local also = plan.also_affected(steps, projects)
    if #also == 0 then
      return run(steps, version)
    end
    -- The version is central: installing another one changes it for the projects not picked
    local central, file = {}, nil
    for _, path in ipairs(projects) do
      local at = solution.central_version(path, id)
      if at then
        file = file or at.file
        if not vim.tbl_contains(central, at.version) then
          table.insert(central, at.version)
        end
      end
    end
    local present, others = table.concat(central, "/"), project_names(also)
    local keep = ("Install %s, the version already there"):format(present)
    local change = ("Change it to %s, for %s too"):format(version, others)
    choose({ keep, change, "Cancel" }, {
      prompt = ("%s is at %s in %s"):format(id, present, vim.fn.fnamemodify(file or "", ":t")),
    }, function(choice)
      if choice == keep then
        run(plan.install(id, pkg, version, projects, true), present)
      elseif choice == change then
        run(steps, version, ", and changed " .. others)
      end
    end)
  end)
end

--- Install the newest version. Transitive packages have no `latest` from the outdated report,
--- and their resolved version is the vulnerable one, so ask the feeds.
local function install_latest(id)
  local pkg = S.model.packages[id:lower()]
  if pkg and pkg.latest then
    return install(id, pkg.latest)
  end
  versions_of(id, function(versions)
    local latest = semver.max(versions, S.prerelease) or versions[1]
    install(id, latest)
  end)
end

local function update(pkg, version)
  local projects = model.projects_below(pkg, version)
  if #projects == 0 then
    notify(pkg.id .. " is already at " .. version .. " or newer everywhere")
    return
  end
  confirm_held(pkg, version, projects, nil, function(chosen)
    S.restore_id = pkg.id
    run_steps(plan.set_version(pkg, version, chosen), chosen, ("Updated %s to %s"):format(pkg.id, version))
  end)
end

--- Where a project's version is written, for the checklists: nothing for the project itself.
---@param ref NugetProjectRef
---@return string
local function origin_note(ref)
  local o = ref.origin
  if not o or o.kind == "project" or o.kind == "unknown" then
    return ""
  elseif o.kind == "override" then
    return "  VersionOverride"
  end
  return "  " .. vim.fn.fnamemodify(o.file or "", ":t") .. (o.kind == "global" and " (global)" or "")
end

--- Checklist of the projects referencing `pkg`, with their version and where it is written.
local function pick_referencing(title, pkg, preselect, cb)
  local state = S
  local items = {}
  for _, path in ipairs(model.project_paths(pkg)) do
    local ref = pkg.projects[path]
    table.insert(items, {
      label = solution.project_name(path),
      detail = model.describe(ref, true) .. origin_note(ref),
      checked = preselect(path, ref),
      value = path,
    })
  end
  checklist.open(title, items, function(projects)
    if projects and #projects > 0 and S == state then
      cb(projects)
    end
  end, { border = S.config.window.border })
end

--- Set `pkg` to exactly `version` in the chosen projects (up or down).
local function set_version(pkg, version)
  pick_referencing(("%s → %s"):format(pkg.id, version), pkg, function(_, ref)
    return not model.is_at(ref, version)
  end, function(projects)
    -- The list just confirmed shows the ranges; that every framework changes is worth saying
    confirm_held(pkg, version, projects, "frameworks", function(chosen)
      S.restore_id = pkg.id
      run_steps(plan.set_version(pkg, version, chosen), chosen, ("Set %s to %s"):format(pkg.id, version))
    end)
  end)
end

local function remove(pkg)
  pick_referencing("Remove " .. pkg.id .. " from", pkg, function()
    return true
  end, function(projects)
    run_steps(
      plan.remove(pkg, projects),
      projects,
      ("Removed %s from %d project%s"):format(pkg.id, #projects, #projects == 1 and "" or "s")
    )
  end)
end

local function consolidate(pkg, version)
  local function apply(v)
    local projects = {}
    for _, path in ipairs(model.project_paths(pkg)) do
      if not model.is_at(pkg.projects[path], v) then
        table.insert(projects, path)
      end
    end
    confirm_held(pkg, v, projects, nil, function(chosen)
      S.restore_id = pkg.id
      run_steps(plan.set_version(pkg, v, chosen), chosen, ("Consolidated %s on %s"):format(pkg.id, v))
    end)
  end
  if version then
    return apply(version)
  end
  local choices = model.versions(pkg)
  if pkg.latest and not vim.tbl_contains(choices, pkg.latest) then
    table.insert(choices, 1, pkg.latest)
  end
  choose(choices, {
    prompt = "Consolidate " .. pkg.id .. " on",
    format_item = function(v)
      return v == pkg.latest and (v .. "  (latest)") or v
    end,
  }, function(choice)
    if choice then
      apply(choice)
    end
  end)
end

---------------------------------------------------------------------------
-- Keymap handlers
---------------------------------------------------------------------------

local actions = {}

function actions.switch(tab)
  return function()
    S.tab = tab
    vim.bo[S.layout.input.buf].modifiable = true
    local text = tab == "browse" and S.search.query or (S.filters[tab] or "")
    vim.api.nvim_buf_set_lines(S.layout.input.buf, 0, -1, false, { text })
    -- A new tab starts at its top. Without forgetting the old rows, the render would keep the
    -- cursor on the package it was on in the previous tab, and the next key would act there.
    S.rows = {}
    S.restore_id = nil
    vim.api.nvim_win_set_cursor(S.layout.list.win, { 1, 0 })
    render()
  end
end

function actions.cycle(step)
  return function()
    local index = 1
    for i, tab in ipairs(TABS) do
      if tab == S.tab then
        index = i
      end
    end
    actions.switch(TABS[(index - 1 + step) % #TABS + 1])()
  end
end

function actions.focus_input()
  vim.api.nvim_set_current_win(S.layout.input.win)
  vim.cmd("startinsert!")
end

--- Menu entries updating `pkg`: to the latest version, labelled with its kind, and to `safe`,
--- the highest on the same major, when there is one.
local function update_entries(pkg, safe)
  local entries = {}
  local bump = model.bump(pkg)
  table.insert(entries, {
    "Update to " .. pkg.latest .. (bump and (" (" .. bump .. ")") or ""),
    function()
      update(pkg, pkg.latest)
    end,
  })
  if safe then
    table.insert(entries, {
      "Update to " .. safe .. " (same major)",
      function()
        update(pkg, safe)
      end,
    })
  end
  return entries
end

--- Ask how to make a major update of `pkg`: to the latest version, or to `safe`, the highest on
--- the same major. Without the versions to find it (a feed that cannot
--- be asked directly), to one picked from the list.
local function choose_update(pkg, safe)
  local entries = update_entries(pkg, safe)
  if not safe then
    table.insert(entries, { "Choose version…", actions.version })
  end
  choose(entries, {
    prompt = pkg.id,
    format_item = function(entry)
      return entry[1]
    end,
  }, function(choice)
    if choice then
      choice[2]()
    end
  end)
end

function actions.primary()
  if busy_guard() then
    return
  end
  local item = current_item()
  if not item then
    return
  end
  if item.kind == "search" then
    return install(item.result.id, item.result.version)
  end
  local pkg = item.package
  if not model.is_direct(pkg) then
    return install_latest(pkg.id)
  end
  local safe = model.safe_update(pkg, S.prerelease)
  if S.tab == "updates" then
    -- A major update: the safe choice one key away
    if safe or (model.bump(pkg) == "major" and not pkg.available) then
      return choose_update(pkg, safe)
    end
    return update(pkg, pkg.latest)
  elseif S.tab == "consolidate" then
    return consolidate(pkg)
  end
  -- Installed: offer what makes sense for this package
  local menu = {}
  if pkg.latest and model.has_update(pkg) then
    vim.list_extend(menu, update_entries(pkg, safe))
  end
  table.insert(menu, { "Choose version…", actions.version })
  if model.is_inconsistent(pkg) then
    table.insert(menu, {
      "Consolidate versions…",
      function()
        consolidate(pkg)
      end,
    })
  end
  table.insert(menu, {
    "Install in more projects…",
    function()
      install(pkg.id, model.versions(pkg)[1])
    end,
  })
  table.insert(menu, {
    "Remove…",
    function()
      remove(pkg)
    end,
  })
  table.insert(menu, { "Open on nuget.org", actions.open_gallery })
  if #pkg.vulnerabilities > 0 then
    table.insert(menu, { "Open advisory", actions.open_advisory })
  end
  choose(menu, {
    prompt = pkg.id,
    format_item = function(entry)
      return entry[1]
    end,
  }, function(choice)
    if choice then
      choice[2]()
    end
  end)
end

function actions.update()
  if busy_guard() then
    return
  end
  local item = current_item()
  if not item or item.kind ~= "package" or not model.is_direct(item.package) then
    return
  end
  local pkg = item.package
  if not pkg.latest then
    notify(checking_updates() and "Still checking for updates…" or (pkg.id .. " is up to date"))
    return
  end
  update(pkg, pkg.latest)
end

--- The confirmation of `U`: the updates grouped by kind, majors last, then what it leaves out.
---@param groups table<NugetBump, {pkg: NugetPackage, versions: string[]}[]>
---@param left {label: string, packages: {id: string}[]}[]
---@return string
local function update_all_prompt(groups, left)
  local parts = {}
  for _, bump in ipairs({ "patch", "minor", "major" }) do
    local list = groups[bump]
    if #list > 0 then
      local names = vim.tbl_map(function(t)
        return t.pkg.id .. " → " .. table.concat(t.versions, "/")
      end, list)
      table.insert(parts, ("%d %s: %s"):format(#list, bump, table.concat(names, ", ")))
    end
  end
  for _, l in ipairs(left) do
    if #l.packages > 0 then
      local names = vim.tbl_map(function(p)
        return p.id
      end, l.packages)
      table.insert(parts, ("%s: %s"):format(l.label, table.concat(names, ", ")))
    end
  end
  return table.concat(parts, " · ")
end

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

--- Update `targets` within the current limit, after confirmation. Each project goes to the
--- version the limit allows from where it is.
---@param targets NugetPackage[]
local function confirm_update_all(targets)
  local m = S.model
  local groups = { patch = {}, minor = {}, major = {} }
  local skipped, unchecked, unreadable, held = {}, {}, {}, {}
  local planned = {}
  for _, pkg in ipairs(targets) do
    local plan_groups, missing, held_in = model.update_plan(pkg, S.max_bump, S.prerelease)
    local bump = model.plan_bump(plan_groups)
    if bump then
      local versions = vim.tbl_map(function(g)
        return g.version
      end, plan_groups)
      table.insert(groups[bump], { pkg = pkg, versions = versions })
      table.insert(planned, { pkg = pkg, groups = plan_groups })
    elseif missing == "versions" then
      table.insert(unchecked, pkg)
    elseif missing == "unreadable" then
      table.insert(unreadable, pkg)
    elseif missing ~= "held" then
      table.insert(skipped, pkg)
    end
    if #held_in > 0 then
      -- Named with its projects when the others are updated
      local where = bump and (" in " .. project_names(held_in)) or ""
      table.insert(held, { id = pkg.id .. where })
    end
  end
  local left = {
    { label = "left as is (pinned, a range or one version per framework)", packages = held },
    { label = "skipped, " .. (limit_label() or ""), packages = skipped },
    { label = "version unreadable", packages = unreadable },
    { label = "not checked, the versions could not be fetched", packages = unchecked },
  }
  if #unchecked > 0 then
    notify(
      ("Could not fetch the versions of %s: press r to reload and try again"):format(
        table.concat(
          vim.tbl_map(function(p)
            return p.id
          end, unchecked),
          ", "
        )
      ),
      vim.log.levels.WARN
    )
  end
  local count = #planned
  if count == 0 then
    local reasons = {}
    for _, l in ipairs(left) do
      if #l.packages > 0 then
        table.insert(reasons, ("%s %s"):format(plural(#l.packages, "package"), l.label))
      end
    end
    notify("Nothing to update: " .. table.concat(reasons, "; "))
    return
  end
  local label = "Update " .. plural(count, "package")
  choose({ label, "Cancel" }, { prompt = update_all_prompt(groups, left) }, function(choice)
    if choice ~= label then
      return
    end
    if S.model ~= m then
      return notify("The package list was reloaded: press U again")
    end
    if busy_guard() then
      return
    end
    -- One combined list, so a restore after shared-file edits happens once at the end
    local steps = {}
    for _, p in ipairs(planned) do
      for _, g in ipairs(p.groups) do
        vim.list_extend(steps, plan.set_version(p.pkg, g.version, g.projects))
      end
    end
    S.marks = {}
    run_ops(step_ops(steps), "Updated " .. plural(count, "package"))
  end)
end

--- Run the network work of `U`, which only goes on while this window shows this list: closing
--- it or reloading cancels it, and `done` is not called then.
---@param items any[]
---@param fn fun(item: any, done: fun())
---@param done fun()
local function fetch_for_update(items, fn, done)
  local state, generation = S, S.generation
  local handle = fast.each_limited(items, 4, function(item, next_one)
    fn(item, function()
      if S == state and S.generation == generation then
        next_one()
      end
    end)
  end, function()
    if S == state and S.generation == generation then
      done()
    end
  end)
  table.insert(S.cancels, handle)
end

--- The versions chosen from the full list of a package, under a limit, that its feed says were
--- unlisted are taken out of it, and the plans made again, until none is: the flat container of
--- the quick checks lists unlisted versions too. A version the feed says nothing about is kept.
---@param targets NugetPackage[]
---@param checked table<string, true> id@version already asked about
---@param done fun()
local function drop_unlisted(targets, checked, done)
  local checks = {}
  for _, pkg in ipairs(targets) do
    if pkg.available then
      for _, g in ipairs((model.update_plan(pkg, S.max_bump, S.prerelease))) do
        local key = (pkg.id .. "@" .. g.version):lower()
        if g.version ~= pkg.latest and not checked[key] then
          checked[key] = true
          table.insert(checks, { pkg = pkg, version = g.version })
        end
      end
    end
  end
  if #checks == 0 then
    return done()
  end
  local dropped = false
  fetch_for_update(checks, function(c, next_one)
    registry.fetch(c.pkg.id, c.version, function(meta)
      if meta and meta.listed == false then
        c.pkg.available = vim.tbl_filter(function(v)
          return v ~= c.version
        end, c.pkg.available)
        dropped = true
      end
      next_one()
    end, (feed_of(c.pkg)))
  end, function()
    if dropped then
      return drop_unlisted(targets, checked, done)
    end
    done()
  end)
end

function actions.update_all()
  if busy_guard() then
    return
  end
  local list = model.updates(S.model)
  local marked = vim.tbl_filter(function(pkg)
    return S.marks[pkg.id:lower()]
  end, list)
  local targets = #marked > 0 and marked or list
  if #targets == 0 then
    notify(checking_updates() and "Still checking for updates…" or view.no_updates(S.model))
    return
  end
  local function finish()
    S.fetching = nil
    sync_timer()
    render()
    confirm_update_all(targets)
  end
  local function verify()
    -- Only the flat container of a feed lists unlisted versions; `dotnet package search` does not
    if S.max_bump == "major" or not fast.enabled(S.config) then
      return finish()
    end
    drop_unlisted(targets, {}, finish)
  end
  -- Under a limit, a package whose versions were never listed (a feed that does not answer, or the
  -- quick checks turned off) and whose latest is beyond it needs its versions first
  local missing = vim.tbl_filter(function(pkg)
    local _, why = model.update_plan(pkg, S.max_bump, S.prerelease)
    return why == "versions"
  end, targets)
  S.fetching = true
  if #missing == 0 then
    return verify()
  end
  notify(("Fetching the versions of %s…"):format(plural(#missing, "package")))
  local state = S
  fetch_for_update(missing, function(pkg, next_one)
    local job = cli.versions(
      pkg.id,
      { prerelease = S.prerelease, sources = S.config.sources, cwd = vim.fs.dirname(S.target.path) },
      function(versions, problems)
        if S ~= state then
          return
        end
        report_problems(problems)
        -- A package with no versions and no problem is skipped, not fetched again; one whose
        -- feed failed stays unlisted, to be reported as not checked
        if #versions > 0 or #problems == 0 then
          pkg.available = versions
        end
        next_one()
      end
    )
    table.insert(S.jobs, job)
  end, verify)
end

--- `b`: the biggest update `U` makes, cycled for the session: major, minor, patch.
function actions.bump_limit()
  local i = 1
  for n, bump in ipairs(BUMP_ORDER) do
    if bump == S.max_bump then
      i = n
    end
  end
  S.max_bump = BUMP_ORDER[i % #BUMP_ORDER + 1]
  notify(S.max_bump == "major" and "U updates to the latest versions" or ("U updates up to " .. S.max_bump))
  render()
end

function actions.version()
  if busy_guard() then
    return
  end
  local item = current_item()
  if not item then
    return
  end
  if item.kind == "search" then
    return pick_version(item.result.id, function(v)
      install(item.result.id, v)
    end)
  end
  local pkg = item.package
  pick_version(pkg.id, function(v)
    if model.is_direct(pkg) then
      if S.tab == "consolidate" then
        consolidate(pkg, v)
      else
        set_version(pkg, v)
      end
    else
      install(pkg.id, v)
    end
  end)
end

function actions.install()
  if busy_guard() then
    return
  end
  local item = current_item()
  if not item then
    return
  end
  if item.kind == "search" then
    return install(item.result.id, item.result.version)
  end
  local pkg = item.package
  if model.is_direct(pkg) then
    -- Adding to more projects: keep the version the others already use
    return install(pkg.id, model.versions(pkg)[1])
  end
  install_latest(pkg.id)
end

function actions.remove()
  if busy_guard() then
    return
  end
  local item = current_item()
  if item and item.kind == "package" and model.is_direct(item.package) then
    remove(item.package)
  end
end

function actions.mark()
  local item = current_item()
  if S.tab ~= "updates" or not item or item.kind ~= "package" then
    return
  end
  local key = item.package.id:lower()
  S.marks[key] = not S.marks[key] or nil
  render_list()
  local row = vim.api.nvim_win_get_cursor(S.layout.list.win)[1]
  if row < #S.rows then
    vim.api.nvim_win_set_cursor(S.layout.list.win, { row + 1, 0 })
  end
end

function actions.prerelease()
  S.prerelease = not S.prerelease
  notify("Prerelease versions " .. (S.prerelease and "included" or "excluded"))
  load()
  if S.search.query ~= "" then
    search(false)
  end
end

function actions.refresh()
  registry.clear_cache()
  changes.clear_cache()
  feeds.clear_cache()
  S.changes_key = nil
  -- The versions shown in project files are asked again too
  local inline = require("nuget.inline")
  if inline.is_enabled() then
    inline.clear_cache()
    inline.refresh_all()
  end
  load()
end

function actions.more()
  if S.tab == "browse" and S.search.more and not S.search.loading then
    search(true)
  end
end

local function item_id()
  local item = current_item()
  return item and (item.kind == "search" and item.result.id or item.package.id)
end

function actions.open_gallery()
  local id = item_id()
  if not id then
    return
  end
  local feed, why = item_feed(current_item())
  if not feed then
    return notify(("%s may not be on nuget.org. %s"):format(id, feeds.explain(why)), vim.log.levels.WARN)
  elseif not feed.nuget_org then
    return notify(("%s comes from %s, not from nuget.org"):format(id, feed.label), vim.log.levels.WARN)
  end
  vim.ui.open(registry.gallery_url(id))
end

function actions.open_project()
  local item = current_item()
  local url = (S.meta and S.meta.project_url) or (item and item.kind == "search" and item.result.project_url)
  if url then
    vim.ui.open(url)
  else
    notify("No project URL for this package", vim.log.levels.WARN)
  end
end

function actions.open_advisory()
  local item = current_item()
  local pkg = item and (item.kind == "search" and S.model.packages[item.result.id:lower()] or item.package)
  if pkg and #pkg.vulnerabilities > 0 then
    vim.ui.open(pkg.vulnerabilities[1].url)
  else
    notify("No known vulnerabilities", vim.log.levels.INFO)
  end
end

--- Open the release notes of the selected package's update, or the comparison with the installed
--- version (the lowest one, when projects differ); a choice when there are both.
function actions.open_changes()
  local item = current_item()
  if not item then
    return
  elseif not S.config.details.fetch then
    return notify("Release notes need `details.fetch`", vim.log.levels.WARN)
  elseif not updatable(item) then
    local pkg = S.model.packages[item_id():lower()]
    local installed = pkg and model.is_direct(pkg)
    return notify(item_id() .. (installed and " has no newer version" or " is not installed directly in any project"))
  end
  local found = S.changes or {}
  local choices = {}
  if found.notes_url then
    table.insert(choices, { label = "Release notes", url = found.notes_url })
  end
  if found.compare_url then
    table.insert(choices, { label = "Compare with the installed version", url = found.compare_url })
  end
  if #choices == 0 then
    if S.changes_state == "loading" then
      notify("Still looking for the release notes of " .. item_id())
    elseif S.changes_state == "failed" then
      notify("Could not look for the release notes of " .. item_id() .. ": press r to try again", vim.log.levels.WARN)
    elseif S.changes_why then
      notify(("No release notes for %s. %s"):format(item_id(), S.changes_why), vim.log.levels.WARN)
    else
      notify("No release notes found for " .. item_id(), vim.log.levels.WARN)
    end
  elseif #choices == 1 then
    vim.ui.open(choices[1].url)
    if S.changes_state == "failed" then
      notify("Could not read the tags on GitHub to compare the versions (r to try again)")
    end
  else
    choose(choices, {
      prompt = "What changed in " .. item_id(),
      format_item = function(choice)
        return choice.label
      end,
    }, function(choice)
      if choice then
        vim.ui.open(choice.url)
      end
    end)
  end
end

function actions.help()
  local lines = {
    "Tabs        1-4 · <Tab> / <S-Tab>",
    "Search      /   (Browse: search NuGet, other tabs: filter)",
    "",
    "⏎           install / actions / update / consolidate",
    "i           install in projects (Browse, or add to more projects)",
    "u           update to the latest version",
    "U           update the marked packages, or all of them (Updates)",
    "b           limit U to minor / patch updates (Updates)",
    "␣           mark for U (Updates)",
    "v           pick a version",
    "d           remove from projects",
    "",
    "]           load more search results",
    "p           include / exclude prerelease versions",
    "r           refresh",
    "o / O / a   open on nuget.org / project site / advisory",
    "c           what changed: release notes / comparison of an update",
    "J / K       scroll the details down / up",
    "q / <Esc>   close",
  }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  -- In a small editor the rest of the keys is a scroll away
  width = math.max(math.min(width + 2, vim.o.columns - 2), 1)
  local height = math.max(math.min(#lines, vim.o.lines - vim.o.cmdheight - 3), 1)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(math.floor((vim.o.lines - vim.o.cmdheight - height - 2) / 2), 0),
    col = math.max(math.floor((vim.o.columns - width - 2) / 2), 0),
    width = width,
    height = height,
    border = S.config.window.border,
    style = "minimal",
    title = " NuGet keys ",
    title_pos = "center",
    zindex = 70,
  })
  for _, lhs in ipairs({ "q", "<Esc>", "?" }) do
    vim.keymap.set("n", lhs, function()
      pcall(vim.api.nvim_win_close, win, true)
    end, { buffer = buf, nowait = true })
  end
end

--- Scroll the details pane by half its height without leaving the list.
function actions.scroll_details(direction)
  return function()
    local win = S.layout.details.win
    local lines = math.max(math.floor(vim.api.nvim_win_get_height(win) / 2), 1)
    vim.api.nvim_win_call(win, function()
      -- <C-e> / <C-y>
      vim.cmd("normal! " .. lines .. (direction > 0 and "\5" or "\25"))
    end)
  end
end

---------------------------------------------------------------------------
-- Window lifecycle
---------------------------------------------------------------------------

function M.close()
  if not S then
    return
  end
  local state = S
  S = nil
  for _, job in ipairs(state.jobs) do
    job.kill()
  end
  for _, c in ipairs(state.cancels or {}) do
    c.cancel()
  end
  if state.search.job then
    state.search.job.kill()
  end
  for _, t in ipairs({ state.timer, state.debounce }) do
    if t then
      t:stop()
      t:close()
    end
  end
  pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
  layout.close(state.layout)
end

local function set_keymaps()
  local function map(bufs, lhs, fn)
    for _, buf in ipairs(bufs) do
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
    end
  end
  local main = { S.layout.list.buf, S.layout.details.buf, S.layout.header.buf }
  for i, tab in ipairs(TABS) do
    map(main, tostring(i), actions.switch(tab))
  end
  map(main, "<Tab>", actions.cycle(1))
  map(main, "<S-Tab>", actions.cycle(-1))
  map(main, "q", M.close)
  map(main, "<Esc>", M.close)
  map(main, "?", actions.help)
  map(main, "/", actions.focus_input)
  map(main, "r", actions.refresh)
  map(main, "p", actions.prerelease)

  local list = { S.layout.list.buf }
  map(list, "<CR>", actions.primary)
  map(list, "i", actions.install)
  map(list, "u", actions.update)
  map(list, "U", actions.update_all)
  map(list, "b", actions.bump_limit)
  map(list, "v", actions.version)
  map(list, "d", actions.remove)
  map(list, "<Space>", actions.mark)
  map(list, "]", actions.more)
  map(list, "o", actions.open_gallery)
  map(list, "O", actions.open_project)
  map(list, "a", actions.open_advisory)
  map(list, "c", actions.open_changes)
  map(list, "J", actions.scroll_details(1))
  map(list, "K", actions.scroll_details(-1))

  -- The input line: typing searches (Browse) or filters (other tabs)
  local input = S.layout.input.buf
  local function leave_input()
    vim.cmd("stopinsert")
    vim.api.nvim_set_current_win(S.layout.list.win)
  end
  for _, mode in ipairs({ "i", "n" }) do
    vim.keymap.set(mode, "<CR>", leave_input, { buffer = input })
    vim.keymap.set(mode, "<Down>", leave_input, { buffer = input })
    vim.keymap.set(mode, "<C-n>", leave_input, { buffer = input })
  end
  vim.keymap.set("i", "<Esc>", leave_input, { buffer = input })
  vim.keymap.set("n", "<Esc>", leave_input, { buffer = input })
  vim.keymap.set("n", "q", M.close, { buffer = input })

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = S.augroup,
    buffer = input,
    callback = function()
      local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(input, 0, -1, false), " "))
      if S.tab ~= "browse" then
        S.filters[S.tab] = text
        render_list()
        render_details()
        return
      end
      if text == S.search.query then
        return
      end
      S.search.query = text
      S.debounce = S.debounce or uv.new_timer()
      S.debounce:stop()
      S.debounce:start(
        S.config.search.debounce,
        0,
        vim.schedule_wrap(function()
          if is_open() then
            search(false)
          end
        end)
      )
    end,
  })
end

local function set_autocmds()
  local wins = {}
  for _, name in ipairs({ "header", "input", "list", "details" }) do
    wins[tostring(S.layout[name].win)] = true
  end
  vim.api.nvim_create_autocmd("WinClosed", {
    group = S.augroup,
    callback = function(ev)
      if wins[ev.match] then
        vim.schedule(M.close)
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = S.augroup,
    callback = function()
      if is_open() then
        layout.resize(S.layout, S.config.window)
        render()
      end
    end,
  })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = S.augroup,
    buffer = S.layout.list.buf,
    callback = render_details,
  })
  -- Focus wandering into the header goes to the list instead
  vim.api.nvim_create_autocmd("WinEnter", {
    group = S.augroup,
    callback = function()
      if is_open() and vim.api.nvim_get_current_win() == S.layout.header.win then
        vim.api.nvim_set_current_win(S.layout.list.win)
      end
    end,
  })
end

---@param config table
---@param target NugetTarget
---@param opts {tab: string?, query: string?, project: string?}
function M.open(config, target, opts)
  local hint_project = opts.project and vim.fs.normalize(vim.fn.fnamemodify(opts.project, ":p")) or nil
  if is_open() then
    if S.target.path == target.path then
      vim.api.nvim_set_current_win(S.layout.list.win)
      if opts.tab then
        actions.switch(opts.tab)()
      end
      if hint_project then
        S.hint_project = hint_project
      end
      if opts.package then
        -- Picked up by the next render, which puts the cursor on it
        S.restore_id = opts.package
        render_list()
        render_details()
      end
      if opts.query then
        M.set_query(opts.query)
      end
      return
    end
    M.close()
  end

  S = {
    config = config,
    target = target,
    layout = layout.open(config.window),
    model = model.new(),
    tab = opts.tab or config.default_tab,
    loading = {},
    jobs = {},
    cancels = {},
    filters = {},
    marks = {},
    search = { query = "", results = {}, loading = false, more = false, skip = 0 },
    prerelease = config.prerelease,
    max_bump = valid_max_bump(config.updates and config.updates.max_bump),
    rows = {},
    hint_project = hint_project,
    augroup = vim.api.nvim_create_augroup("nuget_ui", { clear = true }),
    problems_seen = {},
  }
  set_keymaps()
  set_autocmds()
  actions.switch(S.tab)()
  -- Once the package list is in, the cursor lands on this package
  S.restore_id = opts.package
  load()
  if opts.query and opts.query ~= "" then
    M.set_query(opts.query)
  end
end

--- Search NuGet from the Browse tab, as if `query` had been typed.
---@param query string
function M.set_query(query)
  if not is_open() then
    return
  end
  if S.tab ~= "browse" then
    actions.switch("browse")()
  end
  S.search.query = query
  vim.api.nvim_buf_set_lines(S.layout.input.buf, 0, -1, false, { query })
  search(false)
end

--- For tests and integrations: the live state, nil when closed.
function M.state()
  return S
end

M.actions = actions

return M
