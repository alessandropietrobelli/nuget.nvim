-- Opens the real window against a fake dotnet that replays the fixtures.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h")

local function fake_dotnet(dir)
  local script = dir .. "/dotnet"
  local fixtures = root .. "/fixtures"
  vim.fn.writefile({
    "#!/bin/sh",
    'case "$*" in',
    '  *--outdated*) cat "' .. fixtures .. '/list_outdated.json" ;;',
    '  *--vulnerable*) cat "' .. fixtures .. '/list_vulnerable.json" ;;',
    '  *--deprecated*) cat "' .. fixtures .. '/list_deprecated.json" ;;',
    '  "list "*) [ -f "'
      .. dir
      .. '/list.json" ] && cat "'
      .. dir
      .. '/list.json" && exit 0; cat "'
      .. fixtures
      .. '/list_plain.json" ;;',
    '  "package search"*)',
    '    [ -f "' .. dir .. '/search_slow" ] && sleep 2',
    '    [ -f "' .. dir .. '/search_fails" ] && exit 1',
    '    cat "' .. fixtures .. '/search.json" ;;',
    '  "add "*)',
    '    [ -f "' .. dir .. '/add_slow" ] && sleep 0.5',
    '    echo "$*" >> "' .. dir .. '/calls.log" ;;',
    "  *) exit 1 ;;",
    "esac",
  }, script)
  vim.fn.setfperm(script, "rwxr-xr-x")
  return script
end

describe("window", function()
  local dir, ui, home

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    -- Never the config, or the credentials, of whoever runs the tests
    home, vim.env.HOME = vim.env.HOME, dir
    require("nuget.feeds").clear_cache()
    vim.fn.writefile({}, dir .. "/A.sln")
    require("nuget.cli").cmd = fake_dotnet(dir)
    vim.o.columns, vim.o.lines = 140, 40
    require("nuget").setup({ solution = dir .. "/A.sln", details = { fetch = false }, fast = false })
    ui = require("nuget.ui")
  end)

  after_each(function()
    ui.close()
    vim.env.HOME = home
    vim.fn.delete(dir, "rf")
  end)

  local function wait_loaded()
    assert.is_true(vim.wait(10000, function()
      local s = ui.state()
      return s ~= nil and next(s.loading) == nil
    end, 20))
    return ui.state()
  end

  it("opens four windows that fit the editor and do not overlap", function()
    require("nuget").open()
    local s = wait_loaded()
    local boxes = {}
    for _, name in ipairs({ "header", "input", "list", "details" }) do
      local win = s.layout[name].win
      assert.is_true(vim.api.nvim_win_is_valid(win))
      local pos = vim.api.nvim_win_get_position(win)
      local box = {
        top = pos[1],
        left = pos[2],
        bottom = pos[1] + vim.api.nvim_win_get_height(win) + 1,
        right = pos[2] + vim.api.nvim_win_get_width(win) + 1,
      }
      assert.is_true(box.right < vim.o.columns and box.bottom < vim.o.lines, name)
      boxes[name] = box
    end
    for a, ba in pairs(boxes) do
      for b, bb in pairs(boxes) do
        if a < b then
          local overlap = ba.left <= bb.right and bb.left <= ba.right and ba.top <= bb.bottom and bb.top <= ba.bottom
          -- Borders may touch, contents may not
          if overlap then
            assert.is_true(
              ba.bottom == bb.top - 1 or bb.bottom == ba.top - 1 or ba.right == bb.left - 1 or bb.right == ba.left - 1,
              a .. "/" .. b
            )
          end
        end
      end
    end
  end)

  it("stays inside a small editor", function()
    for _, size in ipairs({ { 80, 24 }, { 60, 18 }, { 40, 12 } }) do
      vim.o.columns, vim.o.lines = size[1], size[2]
      require("nuget").open()
      local s = wait_loaded()
      local wins = vim.tbl_map(function(name)
        return s.layout[name].win
      end, { "header", "input", "list", "details" })
      ui.actions.help()
      table.insert(wins, vim.api.nvim_get_current_win())
      for _, win in ipairs(wins) do
        -- As asked for, not as Neovim moved it to fit
        local c = vim.api.nvim_win_get_config(win)
        local where = ("%dx%d %s"):format(size[1], size[2], vim.inspect(c.title))
        assert.is_true(c.row >= 0 and c.col >= 0, where)
        assert.is_true(c.col + c.width + 2 <= vim.o.columns, where)
        assert.is_true(c.row + c.height + 2 <= vim.o.lines - vim.o.cmdheight, where)
      end
      vim.api.nvim_win_close(0, true)
      ui.close()
    end
  end)

  it("fills the tabs from the reports", function()
    require("nuget").open()
    local s = wait_loaded()
    local header = vim.api.nvim_buf_get_lines(s.layout.header.buf, 0, 1, false)[1]
    assert.matches("%[2 Installed 3%]", header)
    assert.matches("3 Updates 2", header)
    assert.matches("4 Consolidate 2", header)
    assert.equals(3, #vim.tbl_filter(function(l)
      return l.item ~= nil
    end, s.rows))
  end)

  it("switches tabs and closes all windows together", function()
    require("nuget").open()
    local s = wait_loaded()
    ui.actions.switch("updates")()
    assert.matches("^○ Newtonsoft%.Json", vim.api.nvim_buf_get_lines(s.layout.list.buf, 0, 1, false)[1])
    local wins = { s.layout.header.win, s.layout.list.win, s.layout.details.win, s.layout.input.win }
    vim.api.nvim_win_close(s.layout.details.win, true)
    vim.wait(500, function()
      return ui.state() == nil
    end, 10)
    for _, win in ipairs(wins) do
      assert.is_false(vim.api.nvim_win_is_valid(win))
    end
  end)

  it("starts a tab at its top, not on the package the previous tab was on", function()
    require("nuget").open()
    local s = wait_loaded()
    -- Serilog is the last installed package and the second update
    vim.api.nvim_win_set_cursor(s.layout.list.win, { 3, 0 })
    ui.actions.switch("updates")()
    assert.equals(1, vim.api.nvim_win_get_cursor(s.layout.list.win)[1])
    assert.matches("Newtonsoft%.Json", vim.api.nvim_get_current_line())
  end)

  it("keeps showing the packages while it reloads", function()
    require("nuget").open()
    local s = wait_loaded()
    local before = vim.api.nvim_buf_get_lines(s.layout.list.buf, 0, -1, false)
    ui.actions.refresh()
    -- The reload has started but its list is not in yet
    assert.is_true(s.loading.plain)
    assert.same(before, vim.api.nvim_buf_get_lines(s.layout.list.buf, 0, -1, false))
    wait_loaded()
    assert.same(before, vim.api.nvim_buf_get_lines(s.layout.list.buf, 0, -1, false))
  end)

  local function current_id(s)
    local row = vim.api.nvim_win_get_cursor(s.layout.list.win)[1]
    local item = s.rows[row] and s.rows[row].item
    return item and item.package and item.package.id
  end

  it("opens on a package", function()
    require("nuget").open({ package = "Serilog" })
    local s = wait_loaded()
    assert.equals("installed", s.tab)
    assert.equals("Serilog", current_id(s))
  end)

  it("moves to a package and takes the project hint when it is already open", function()
    require("nuget").open()
    local s = wait_loaded()
    require("nuget").open({ package = "Microsoft.Azure.Storage.Blob", project = dir .. "/Api/Api.csproj" })
    assert.equals("Microsoft.Azure.Storage.Blob", current_id(s))
    assert.equals(vim.fs.normalize(dir .. "/Api/Api.csproj"), s.hint_project)
  end)

  it("tells other plugins when packages changed", function()
    local events = {}
    local au = vim.api.nvim_create_autocmd("User", {
      pattern = "NugetPackagesChanged",
      callback = function(ev)
        table.insert(events, ev.data)
      end,
    })
    require("nuget").open({ package = "Serilog" })
    local s = wait_loaded()
    ui.actions.update()
    assert.is_true(vim.wait(5000, function()
      return #events > 0
    end, 20))
    vim.api.nvim_del_autocmd(au)
    assert.equals(s.target.path, events[1].target)
    -- Serilog is at 2.10.0 in Api and 3.0.0 in Lib: both are updated to the latest
    local calls = vim.fn.readfile(dir .. "/calls.log")
    assert.equals(2, #calls)
    assert.matches("package Serilog %-%-version 4%.4%.0", calls[1])
  end)

  -- U under a limit. The fake dotnet lists only 4.4.0 for any package, so Serilog, whose
  -- versions the window never had, is fetched and then skipped.
  local function limited(max_bump)
    require("nuget").setup({
      solution = dir .. "/A.sln",
      details = { fetch = false },
      fast = false,
      updates = { max_bump = max_bump },
    })
    require("nuget").open({ tab = "updates" })
    local s = wait_loaded()
    s.model.packages["newtonsoft.json"].available = { "12.0.1", "12.0.3", "13.0.1", "13.0.4" }
    return s
  end

  --- Answer every vim.ui.select with `pick` (an index, or a function of the items) and collect
  --- what was asked; messages are collected too.
  local function answering(pick)
    local asked, messages = {}, {}
    local select, notify = vim.ui.select, vim.notify
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.ui.select = function(items, opts, on_choice)
      local labels = vim.tbl_map(function(item)
        return opts.format_item and opts.format_item(item) or item
      end, items)
      table.insert(asked, { prompt = opts.prompt, items = labels })
      local i = type(pick) == "function" and pick(labels) or pick
      on_choice(i and items[i])
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.notify = function(msg, level)
      table.insert(messages, { msg = msg, level = level })
    end
    return asked, messages, function()
      vim.ui.select, vim.notify = select, notify
    end
  end

  local function calls(n)
    vim.wait(5000, function()
      return vim.fn.filereadable(dir .. "/calls.log") == 1 and #vim.fn.readfile(dir .. "/calls.log") >= n
    end, 20)
    return vim.fn.filereadable(dir .. "/calls.log") == 1 and vim.fn.readfile(dir .. "/calls.log") or {}
  end

  local function said(messages, pattern)
    return vim.iter(messages):any(function(m)
      return m.msg:find(pattern) ~= nil
    end)
  end

  it("limits U to updates within the major version, project by project, and says what it skips", function()
    limited("minor")
    local asked, _, restore = answering(1)
    ui.actions.update_all()
    local log = calls(2)
    restore()
    assert.equals("1 patch: Newtonsoft.Json → 12.0.3/13.0.4 · skipped, ≤ minor: Serilog", asked[1].prompt)
    table.sort(log)
    assert.equals(2, #log)
    -- Api stays on 12.x; Lib, already on 13.0.1, gets its patch
    assert.matches("Api%.csproj package Newtonsoft%.Json %-%-version 12%.0%.3", log[1])
    assert.matches("Lib%.csproj package Newtonsoft%.Json %-%-version 13%.0%.4", log[2])
  end)

  it("limits only the marked packages when some are marked", function()
    local s = limited("minor")
    s.marks = { serilog = true }
    local asked, messages, restore = answering(1)
    ui.actions.update_all()
    vim.wait(5000, function()
      return #messages > 1
    end, 20)
    restore()
    assert.equals(0, #asked)
    assert.is_true(said(messages, "^Nothing to update: 1 package skipped, ≤ minor$"))
  end)

  it("updates what the limit allows once the versions are fetched", function()
    local s = limited("minor")
    -- Serilog at 2.10.0 in Api and 4.3.0 in Lib: Lib's minor update needs no list, Api's major does
    for path, ref in pairs(s.model.packages["serilog"].projects) do
      if path:match("Lib") then
        ref.requested, ref.resolved = "4.3.0", "4.3.0"
      end
    end
    local asked, _, restore = answering(2)
    ui.actions.update_all()
    vim.wait(5000, function()
      return #asked > 0
    end, 20)
    restore()
    assert.equals("1 patch: Newtonsoft.Json → 12.0.3/13.0.4 · 1 minor: Serilog → 4.4.0", asked[1].prompt)
    assert.same({ "4.4.0" }, s.model.packages["serilog"].available)
  end)

  it("reports the packages whose versions could not be fetched, instead of skipping them", function()
    limited("minor")
    vim.fn.writefile({}, dir .. "/search_fails")
    local asked, messages, restore = answering(2)
    ui.actions.update_all()
    vim.wait(5000, function()
      return #asked > 0
    end, 20)
    restore()
    assert.matches("not checked, the versions could not be fetched: Serilog", asked[1].prompt)
    assert.is_true(said(messages, "Could not fetch the versions of Serilog: press r"))
    assert.is_nil(ui.state().model.packages["serilog"].available, "fetched again next time")
  end)

  it("does not ask twice, nor act, while U is fetching", function()
    limited("minor")
    vim.fn.writefile({}, dir .. "/search_slow")
    local asked, messages, restore = answering(2)
    ui.actions.update_all()
    ui.actions.update_all()
    ui.actions.update()
    vim.wait(5000, function()
      return #asked > 0
    end, 20)
    vim.wait(300)
    restore()
    assert.equals(1, #asked)
    assert.is_true(said(messages, "Wait for the current operation"))
  end)

  it("drops what U was fetching when the window closes, and asks nothing in the next one", function()
    limited("minor")
    vim.fn.writefile({}, dir .. "/search_slow")
    local asked, _, restore = answering(2)
    vim.v.errmsg = ""
    ui.actions.update_all()
    ui.close()
    require("nuget").open({ tab = "updates" })
    wait_loaded()
    vim.wait(2500)
    restore()
    assert.equals(0, #asked)
    assert.equals("", vim.v.errmsg)
  end)

  it("finishes an update when the window closes, and says so", function()
    vim.fn.writefile({}, dir .. "/add_slow")
    require("nuget").open({ package = "Serilog" })
    wait_loaded()
    local events = 0
    local au = vim.api.nvim_create_autocmd("User", {
      pattern = "NugetPackagesChanged",
      callback = function()
        events = events + 1
      end,
    })
    local _, messages, restore = answering(1)
    vim.v.errmsg = ""
    ui.actions.update()
    ui.close()
    vim.wait(5000, function()
      return events > 0 and #messages > 0
    end, 20)
    restore()
    vim.api.nvim_del_autocmd(au)
    assert.equals(2, #calls(2), "both projects")
    assert.equals(1, events)
    assert.is_true(said(messages, "^Updated Serilog to 4%.4%.0$"))
    assert.is_nil(ui.state())
    assert.equals("", vim.v.errmsg)
  end)

  it("knows of an operation started by a window closed meanwhile", function()
    vim.fn.writefile({}, dir .. "/add_slow")
    require("nuget").open({ package = "Serilog" })
    wait_loaded()
    local asked, messages, restore = answering(1)
    ui.actions.update()
    ui.close()
    require("nuget").open({ tab = "updates" })
    local s = ui.state()
    local header = vim.api.nvim_buf_get_lines(s.layout.header.buf, 0, 1, false)[1]
    assert.matches("Updating Serilog", header)
    ui.actions.update_all()
    ui.actions.update()
    assert.is_true(said(messages, "Wait for the current operation"))
    -- Its list is read once the operation has ended
    wait_loaded()
    restore()
    assert.equals(0, #asked)
    assert.equals(2, #calls(2))
    assert.is_true(s.model.loaded.plain)
    assert.is_not_nil(current_id(s))
  end)

  it("drops the versions fetched for a window that closed", function()
    require("nuget").open({ package = "Serilog" })
    wait_loaded()
    vim.fn.writefile({}, dir .. "/search_slow")
    local asked, _, restore = answering(1)
    vim.v.errmsg = ""
    ui.actions.version()
    ui.close()
    vim.wait(2500)
    restore()
    assert.equals(0, #asked)
    assert.equals("", vim.v.errmsg)
  end)

  it("leaves pinned versions out of U, and asks before u replaces one", function()
    require("nuget").open({ tab = "updates", package = "Serilog" })
    local s = wait_loaded()
    local serilog = s.model.packages["serilog"]
    for path, ref in pairs(serilog.projects) do
      if path:match("Api") then
        ref.requested = "[2.10.0]"
      end
    end
    local asked, _, restore = answering(nil)
    ui.actions.update_all()
    ui.actions.update()
    restore()
    assert.matches("Serilog → 4%.4%.0", asked[1].prompt)
    assert.matches("left as is %(pinned, a range or one version per framework%): Serilog in Api$", asked[1].prompt)
    assert.equals("Serilog is [2.10.0] in Api", asked[2].prompt)
    assert.same({ "Replace with 4.4.0", "Leave as is, change only the other projects", "Cancel" }, asked[2].items)
    assert.equals(0, vim.fn.filereadable(dir .. "/calls.log"))

    asked, _, restore = answering(2)
    ui.actions.update()
    local log = calls(1)
    vim.wait(200)
    restore()
    assert.equals(1, #asked)
    assert.equals(1, #log)
    assert.matches("Lib%.csproj package Serilog", log[1])
  end)

  it("asks before an install changes the central version of other projects", function()
    local function write(name, text)
      vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. name), "p")
      vim.fn.writefile({ text }, dir .. "/" .. name)
    end
    write(
      "Directory.Packages.props",
      "<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>"
        .. '<ItemGroup><PackageVersion Include="Serilog" Version="2.10.0" /></ItemGroup></Project>'
    )
    write("A/A.csproj", '<Project><ItemGroup><PackageReference Include="Serilog" /></ItemGroup></Project>')
    write("B/B.csproj", "<Project />")
    local a = { id = "Serilog", requestedVersion = "2.10.0", resolvedVersion = "2.10.0" }
    write(
      "list.json",
      vim.json.encode({
        projects = {
          { path = dir .. "/A/A.csproj", frameworks = { { framework = "net8.0", topLevelPackages = { a } } } },
          { path = dir .. "/B/B.csproj", frameworks = { { framework = "net8.0", topLevelPackages = {} } } },
        },
      })
    )
    local checklist = require("nuget.ui.checklist")
    local open = checklist.open
    ---@diagnostic disable-next-line: duplicate-set-field
    checklist.open = function(_, items, cb)
      cb({ items[2].value })
    end
    require("nuget").open({ query = "serilog" })
    local s = wait_loaded()
    assert.is_true(vim.wait(5000, function()
      return s.rows[1].item ~= nil
    end, 10))
    s.rows[1].item.result = { id = "Serilog", version = "4.4.0" }
    local function install(pick)
      local asked, messages, restore = answering(pick)
      ui.actions.primary()
      vim.wait(pick and 5000 or 100, function()
        return #messages > 0
      end, 10)
      restore()
      return asked[1], messages[1] and messages[1].msg
    end
    local asked, message = install(nil)
    assert.equals("Serilog is at 2.10.0 in Directory.Packages.props", asked.prompt)
    assert.same({ "Install 2.10.0, the version already there", "Change it to 4.4.0, for A too", "Cancel" }, asked.items)
    assert.is_nil(message)
    assert.equals(0, vim.fn.filereadable(dir .. "/calls.log"))

    asked, message = install(1)
    assert.is_not_nil(asked)
    assert.equals("Installed Serilog 2.10.0 in 1 project", message)
    wait_loaded()
    s.rows[1].item.result = { id = "Serilog", version = "4.4.0" }
    asked, message = install(2)
    checklist.open = open
    assert.is_not_nil(asked)
    assert.equals("Installed Serilog 4.4.0 in 1 project, and changed A", message)
    local log = calls(2)
    assert.matches("B%.csproj package Serilog$", log[1])
    assert.matches("B%.csproj package Serilog %-%-version 4%.4%.0$", log[2])
  end)

  it("takes an unlisted version out of the ones U goes to", function()
    local s = limited("minor")
    s.config.fast = true
    local registry = require("nuget.registry")
    local fetch = registry.fetch
    ---@diagnostic disable-next-line: duplicate-set-field
    registry.fetch = function(id, version, cb)
      vim.schedule(function()
        cb({ id = id, version = version, listed = version ~= "12.0.3" })
      end)
    end
    s.model.packages["newtonsoft.json"].available = { "12.0.1", "12.0.2", "12.0.3", "13.0.1", "13.0.4" }
    s.model.packages["serilog"].available = { "2.10.0", "3.0.0", "4.4.0" }
    local asked, _, restore = answering(2)
    ui.actions.update_all()
    vim.wait(5000, function()
      return #asked > 0
    end, 20)
    restore()
    registry.fetch = fetch
    assert.equals("1 patch: Newtonsoft.Json → 12.0.2/13.0.4 · skipped, ≤ minor: Serilog", asked[1].prompt)
  end)

  it("offers the same major next to a major update on enter", function()
    local s = limited("major")
    vim.api.nvim_win_set_cursor(s.layout.list.win, { 1, 0 })
    local asked, _, restore = answering(2)
    ui.actions.primary()
    local log = calls(1)
    restore()
    assert.same({ "Update to 13.0.4 (major)", "Update to 12.0.3 (same major)" }, asked[1].items)
    assert.equals(1, #log)
    assert.matches("Api%.csproj package Newtonsoft%.Json %-%-version 12%.0%.3", log[1])
  end)

  it("offers to choose a version for a major update whose versions are not known", function()
    limited("major")
    local s = ui.state()
    vim.api.nvim_win_set_cursor(s.layout.list.win, { 2, 0 })
    local asked, _, restore = answering(nil)
    ui.actions.primary()
    restore()
    assert.same({ "Update to 4.4.0 (major)", "Choose version…" }, asked[1].items)
  end)

  describe("with a private feed", function()
    local changes, fast, feeds = require("nuget.changes"), require("nuget.fast"), require("nuget.feeds")
    local registry = require("nuget.registry")
    local private = {
      name = "private",
      label = "private",
      url = "https://feed.example.com/index.json",
      remote = true,
      nuget_org = false,
    }
    local saved, asked, folders, opened, messages, why

    before_each(function()
      saved = {
        { fast, "latest", fast.latest },
        { fast, "advisories", fast.advisories },
        { fast, "why_disabled", fast.why_disabled },
        { feeds, "of", feeds.of },
        { registry, "fetch", registry.fetch },
        { changes, "fetch", changes.fetch },
        { vim.ui, "open", vim.ui.open },
        { vim.ui, "select", vim.ui.select },
        { vim, "notify", vim.notify },
      }
      asked, folders, opened, messages, why = {}, {}, {}, {}, nil
      -- Serilog is private, and the feed of Newtonsoft.Json cannot be told
      feeds.of = function(id, folder)
        folders[folder] = true
        if id == "Newtonsoft.Json" then
          return nil, "unknown"
        end
        return id == "Serilog" and private or feeds.nuget_org
      end
      fast.why_disabled = function() end
      local function record(what, id, feed)
        table.insert(asked, { what = what, id = id, feed = feed })
      end
      fast.latest = function(ids, opts, _, on_done)
        for _, id in ipairs(ids) do
          record("latest", id, opts.feed_of(id))
        end
        vim.schedule(on_done)
        return { cancel = function() end }
      end
      fast.advisories = function(cb)
        vim.schedule(function()
          cb({})
        end)
      end
      registry.fetch = function(id, version, cb, feed)
        record("metadata", id .. "@" .. version, feed)
        vim.schedule(function()
          cb(nil, false, why or (not feed and "unknown") or nil)
        end)
      end
      changes.fetch = function(id, _, _, cb, feed)
        record("changes", id, feed)
        cb(feed and not why and {} or nil, false, why or (not feed and "unknown") or nil)
      end
      vim.ui.open = function(url)
        table.insert(opened, url)
      end
      vim.ui.select = function(_, _, cb)
        cb(nil)
      end
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.notify = function(msg)
        table.insert(messages, msg)
      end
      require("nuget").setup({ solution = dir .. "/A.sln" })
    end)

    after_each(function()
      ui.close()
      for _, s in ipairs(saved) do
        s[1][s[2]] = s[3]
      end
    end)

    local function select(s, id)
      for row, line in ipairs(s.rows) do
        if line.item and line.item.package.id == id then
          vim.api.nvim_win_set_cursor(s.layout.list.win, { row, 0 })
          vim.api.nvim_exec_autocmds("CursorMoved", { buffer = s.layout.list.buf })
          return
        end
      end
      error(id .. " is not in the list")
    end

    local function requests(what, id)
      return vim.tbl_filter(function(r)
        return r.what == what and vim.startswith(r.id, id)
      end, asked)
    end

    local function wait_asked(what, id)
      assert.is_true(vim.wait(2000, function()
        return #requests(what, id) > 0
      end, 10))
    end

    it("shows the packages before the quick checks end, and keeps them during a reload", function()
      local finish
      fast.latest = function(_, _, _, on_done)
        finish = on_done
        return { cancel = function() end }
      end
      require("nuget").open()
      local s = ui.state()
      assert.matches("Loading packages", s.rows[1].text)
      local seen_empty = false
      assert.is_true(vim.wait(5000, function()
        seen_empty = seen_empty or s.rows[1].text:find("No packages", 1, true) ~= nil
        return s.rows[1].item ~= nil
      end, 5))
      assert.is_false(seen_empty)
      assert.is_true(s.loading.fast_latest)
      -- Known already, so they can be acted on
      assert.is_false(s.stale)
      ui.actions.switch("updates")()
      assert.is_not_nil(finish)

      ui.actions.switch("installed")()
      finish()
      local shown = s.model
      finish = nil
      ui.actions.refresh()
      assert.is_true(vim.wait(5000, function()
        return finish ~= nil
      end, 5))
      assert.equals(shown, s.model, "the list on screen stays until the new one knows as much")
      finish()
      assert.is_true(vim.wait(5000, function()
        return s.model ~= shown
      end, 5))
    end)

    it("asks it, and nobody else, about its packages", function()
      require("nuget").open({ tab = "updates" })
      local s = wait_loaded()
      select(s, "Serilog")
      wait_asked("changes", "Serilog")
      select(s, "Newtonsoft.Json")
      wait_asked("changes", "Newtonsoft.Json")
      -- What U asks to leave out unlisted versions
      s.max_bump = "minor"
      s.model.packages["serilog"].available = { "2.10.0", "2.12.0", "4.4.0" }
      ui.actions.update_all()
      assert.is_true(vim.wait(2000, function()
        return #requests("metadata", "Serilog@2.12.0") > 0
      end, 10))
      for _, what in ipairs({ "latest", "metadata", "changes" }) do
        assert.is_true(#requests(what, "Serilog") > 0, what)
        for _, r in ipairs(requests(what, "Serilog")) do
          assert.equals(private, r.feed, what)
        end
        for _, r in ipairs(requests(what, "Newtonsoft.Json")) do
          assert.is_nil(r.feed, what)
        end
      end
      for folder in pairs(folders) do
        assert.is_not_nil(vim.iter(s.model.projects):find(function(path)
          return vim.fs.dirname(path) == folder
        end))
      end
    end)

    it("does not look for its packages on nuget.org, nor for those of an unknown feed", function()
      require("nuget").open({ tab = "updates" })
      local s = wait_loaded()
      select(s, "Serilog")
      ui.actions.open_gallery()
      assert.equals("Serilog comes from private, not from nuget.org", messages[#messages])
      select(s, "Newtonsoft.Json")
      ui.actions.open_gallery()
      assert.matches("^Newtonsoft%.Json may not be on nuget%.org%. Its feed is not known", messages[#messages])
      assert.same({}, opened)
    end)

    it("says why there are no details or release notes, instead of that there are none", function()
      require("nuget").open({ tab = "updates" })
      local s = wait_loaded()
      local function pane()
        return table.concat(vim.api.nvim_buf_get_lines(s.layout.details.buf, 0, -1, false), " ")
      end
      select(s, "Newtonsoft.Json")
      wait_asked("changes", "Newtonsoft.Json")
      assert.matches("Its feed is not known", pane())
      ui.actions.open_changes()
      assert.matches("^No release notes for Newtonsoft%.Json%. Its feed is not known", messages[#messages])
      why = "denied"
      select(s, "Serilog")
      wait_asked("changes", "Serilog")
      vim.wait(50)
      assert.matches("private does not let nuget%.nvim in", pane())
      ui.actions.open_changes()
      assert.matches("private does not let nuget%.nvim in", messages[#messages])
    end)

    it("asks nobody about a search result whose feed is not one of ours", function()
      require("nuget").open()
      local s = wait_loaded()
      local result = { id = "Newtonsoft.Json", version = "1.0.0", source = "somewhere else" }
      asked = {}
      s.tab = "browse"
      s.search.query, s.search.results = "json", { result }
      s.rows = {}
      ui.actions.prerelease()
      assert.is_true(vim.wait(2000, function()
        return #requests("metadata", "Newtonsoft.Json") > 0
      end, 10))
      for _, r in ipairs(requests("metadata", "Newtonsoft.Json")) do
        assert.is_nil(r.feed)
      end
    end)
  end)

  it("cycles the limit of U with b, and shows it in the hints", function()
    require("nuget").open({ tab = "updates" })
    local s = wait_loaded()
    local function hints()
      return table.concat(vim.api.nvim_buf_get_lines(s.layout.header.buf, 0, -1, false), "\n")
    end
    assert.matches("U update marked/all · b limit", hints())
    ui.actions.bump_limit()
    assert.equals("minor", s.max_bump)
    assert.matches("U update marked/all %(≤ minor%)", hints())
    ui.actions.bump_limit()
    ui.actions.bump_limit()
    assert.equals("major", s.max_bump)
  end)

  it("falls back to major updates for a limit it does not know", function()
    local warnings = {}
    local notify = vim.notify
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.notify = function(msg)
      table.insert(warnings, msg)
    end
    require("nuget").setup({
      solution = dir .. "/A.sln",
      details = { fetch = false },
      fast = false,
      updates = { max_bump = "minro" },
    })
    require("nuget").open()
    local s = wait_loaded()
    vim.notify = notify
    assert.equals("major", s.max_bump)
    assert.matches("updates.max_bump must be", warnings[1])
  end)

  describe("release notes", function()
    local changes = require("nuget.changes")
    local registry = require("nuget.registry")
    local fetch, metadata, open, select, notify, asked, opened, messages, answer

    before_each(function()
      fetch, metadata = changes.fetch, registry.fetch
      open, select, notify = vim.ui.open, vim.ui.select, vim.notify
      asked, opened, messages = {}, {}, {}
      answer = { { notes_url = "https://example.com/notes" } }
      changes.clear_cache()
      registry.fetch = function(_, _, cb)
        cb(nil)
      end
      changes.fetch = function(id, from, to, cb)
        table.insert(asked, ("%s %s %s"):format(id, from, to))
        cb(answer[1], answer[2])
      end
      vim.ui.open = function(url)
        table.insert(opened, url)
      end
      ---@diagnostic disable-next-line: duplicate-set-field
      vim.notify = function(msg)
        table.insert(messages, msg)
      end
      require("nuget").setup({ solution = dir .. "/A.sln", fast = false })
    end)

    after_each(function()
      ui.close()
      changes.fetch, registry.fetch = fetch, metadata
      vim.ui.open, vim.ui.select, vim.notify = open, select, notify
    end)

    local function details()
      return table.concat(vim.api.nvim_buf_get_lines(ui.state().layout.details.buf, 0, -1, false), "\n")
    end

    local function move(row)
      local list = ui.state().layout.list
      vim.api.nvim_win_set_cursor(list.win, { row, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = list.buf })
    end

    local function settled()
      require("nuget").open({ tab = "updates" })
      wait_loaded()
      assert.is_true(vim.wait(2000, function()
        return #asked > 0
      end, 10))
    end

    it("asks from the lowest installed version, and c opens the only link", function()
      settled()
      assert.equals("Newtonsoft.Json 12.0.1 13.0.4", asked[#asked])
      assert.matches("Notes   https://example%.com/notes", details())
      vim.api.nvim_set_current_win(ui.state().layout.list.win)
      vim.api.nvim_feedkeys("c", "xt", false)
      assert.same({ "https://example.com/notes" }, opened)
      assert.same({}, messages)
    end)

    it("asks which one to open when there is a comparison too", function()
      answer = { { notes_url = "https://example.com/notes", compare_url = "https://example.com/compare" } }
      vim.ui.select = function(items, _, cb)
        cb(items[2])
      end
      settled()
      ui.actions.open_changes()
      assert.same({ "https://example.com/compare" }, opened)
    end)

    it("does not ask for a package the cursor only passes over", function()
      settled()
      asked = {}
      for _, row in ipairs({ 2, 1, 2 }) do
        move(row)
        vim.wait(20)
      end
      assert.same({}, asked)
      ui.actions.open_changes()
      assert.matches("Still looking for the release notes of Serilog", messages[#messages])
      assert.is_true(vim.wait(2000, function()
        return #asked > 0
      end, 10))
      for _, a in ipairs(asked) do
        assert.equals("Serilog 2.10.0 4.4.0", a)
      end
    end)

    it("starts waiting again for a package the cursor comes back to", function()
      settled()
      -- Requests of the loading itself may still be on their way
      vim.wait(300)
      asked = {}
      move(2)
      vim.wait(150)
      move(1)
      move(2)
      vim.wait(150)
      assert.same({}, asked)
      assert.is_true(vim.wait(2000, function()
        return #asked > 0
      end, 10))
      assert.same({ "Serilog 2.10.0 4.4.0" }, asked)
    end)

    it("drops an answer for a package the cursor has left", function()
      local pending = {}
      changes.fetch = function(id, _, _, cb)
        table.insert(asked, id)
        table.insert(pending, cb)
      end
      settled()
      move(2)
      for _, cb in ipairs(pending) do
        cb({ notes_url = "https://example.com/json" })
      end
      assert.not_matches("example%.com/json", details())
      ui.actions.open_changes()
      assert.same({}, opened)
    end)

    it("shows at once the links it already has", function()
      local cached = changes.cached
      changes.cached = function()
        return { notes_url = "https://example.com/cached" }
      end
      require("nuget").open({ tab = "updates" })
      wait_loaded()
      local text = details()
      changes.cached = cached
      assert.matches("example%.com/cached", text)
      assert.same({}, asked)
    end)

    it("asks again after r", function()
      answer = { nil, true }
      settled()
      local cleared, clear = 0, changes.clear_cache
      changes.clear_cache = function()
        cleared = cleared + 1
        clear()
      end
      ui.actions.refresh()
      changes.clear_cache = clear
      assert.equals(1, cleared)
      ui.actions.open_changes()
      assert.matches("Still looking", messages[#messages])
      wait_loaded()
    end)

    it("opens the notes and says so when the tags could not be read", function()
      answer = { { notes_url = "https://example.com/notes" }, true }
      settled()
      ui.actions.open_changes()
      assert.same({ "https://example.com/notes" }, opened)
      assert.matches("Could not read the tags", messages[#messages])
    end)

    it("asks nothing with details.fetch off", function()
      require("nuget").setup({ solution = dir .. "/A.sln", fast = false, details = { fetch = false } })
      require("nuget").open({ tab = "updates" })
      wait_loaded()
      vim.wait(400)
      assert.same({}, asked)
      ui.actions.open_changes()
      assert.matches("details%.fetch", messages[#messages])
    end)

    it("says when a package has no newer version, or is not installed", function()
      require("nuget").open({ tab = "installed" })
      local s = wait_loaded()
      vim.wait(400)
      asked = {}
      move(1)
      assert.matches("Microsoft%.Azure%.Storage%.Blob", vim.api.nvim_buf_get_lines(s.layout.list.buf, 0, 1, false)[1])
      ui.actions.open_changes()
      assert.matches("Storage%.Blob has no newer version", messages[#messages])
      s.model.packages["microsoft.azure.storage.blob"].projects = {}
      ui.actions.open_changes()
      assert.matches("is not installed directly", messages[#messages])
      vim.wait(400)
      assert.same({}, asked)
    end)

    it("says when the release notes could not be looked for, or there are none", function()
      answer = { nil, true }
      settled()
      ui.actions.open_changes()
      assert.matches("Could not look for the release notes of Newtonsoft%.Json", messages[#messages])
      ui.close()
      answer, asked = { {} }, {}
      settled()
      ui.actions.open_changes()
      assert.matches("No release notes found", messages[#messages])
      assert.same({}, opened)
    end)
  end)

  it("searches from the Browse tab", function()
    require("nuget").open({ query = "Serilog" })
    local s = wait_loaded()
    assert.is_true(vim.wait(5000, function()
      return #s.search.results > 0
    end, 20))
    assert.equals("browse", s.tab)
    assert.matches("^Serilog", vim.api.nvim_buf_get_lines(s.layout.list.buf, 0, 1, false)[1])
  end)
end)
