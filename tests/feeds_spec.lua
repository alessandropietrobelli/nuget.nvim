-- Which feed a package comes from, and requests to a private feed: a real HTTP server on
-- localhost, asked with the real curl.
local changes = require("nuget.changes")
local fast = require("nuget.fast")
local feeds = require("nuget.feeds")
local nuget = require("nuget")
local nuget_health = require("nuget.health")
local registry = require("nuget.registry")

local uv = vim.uv or vim.loop
local VARS = { "HOME", "NUGET_PACKAGES", "FEED_TOKEN", "NuGetPackageSourceCredentials_private" }

local root, home, saved

local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(vim.split(text, "\n"), path)
end

--- nuget.config of the project folder, or of another one.
local function config(text, path)
  write(path or (root .. "/src/nuget.config"), "<?xml version='1.0'?>\n<configuration>" .. text .. "</configuration>")
  feeds.clear_cache()
end

local function downloaded(id, version, source)
  local folder = ("%s/.nuget/packages/%s/%s"):format(home, id, version)
  write(folder .. "/.nupkg.metadata", vim.json.encode({ version = 2, source = source }))
  feeds.clear_cache()
end

local function name_of(id, sources)
  local feed = feeds.of(id, root .. "/src", sources)
  return feed and feed.name or nil
end

local function set_up()
  saved = {}
  for _, name in ipairs(VARS) do
    saved[name] = vim.env[name] or false
    vim.env[name] = nil
  end
  root = vim.fn.tempname()
  home = root .. "/home"
  vim.fn.mkdir(root .. "/src", "p")
  vim.env.HOME = home
  -- The user's file is there, and empty: the sources are those of each test
  write(home .. "/.nuget/NuGet/NuGet.Config", "<configuration></configuration>")
  feeds.clear_cache()
  registry.clear_cache()
  changes.clear_cache()
end

local function tear_down()
  for _, name in ipairs(VARS) do
    vim.env[name] = saved[name] or nil
  end
  vim.fn.delete(root, "rf")
  feeds.clear_cache()
end

local PRIVATE = "https://feed.example.com/v3/index.json"
local TWO = '<packageSources><add key="nuget.org" value="https://api.nuget.org/v3/index.json" />'
  .. '<add key="private" value="'
  .. PRIVATE
  .. '" /></packageSources>'

describe("the feed of a package", function()
  before_each(set_up)
  after_each(tear_down)

  it("is the only one there is, unless the package was downloaded from elsewhere", function()
    config('<packageSources><add key="nuget.org" value="https://api.nuget.org/v3/index.json" /></packageSources>')
    assert.equals("nuget.org", name_of("Any.Package"))
    downloaded("my.package", "1.0.0", "https://old.example.com/v3/index.json")
    assert.is_nil(name_of("My.Package"))
    downloaded("local.package", "1.0.0", "/feeds/local")
    assert.is_nil(name_of("Local.Package"))
    downloaded("fsharp.core", "9.0.0", "/usr/share/dotnet/library-packs")
    assert.equals("nuget.org", name_of("FSharp.Core"))
  end)

  it("is the one it was downloaded from, and unknown before that", function()
    config(TWO)
    assert.is_nil(name_of("My.Package"))
    downloaded("my.package", "1.0.0", PRIVATE:upper() .. "/")
    assert.equals("private", name_of("My.Package"))
    downloaded("serilog", "4.0.0", "https://api.nuget.org/v3/index.json")
    assert.equals("nuget.org", name_of("Serilog"))
    -- A newer version packed locally says nothing about the feed
    downloaded("my.package", "2.0.0-local", "/feeds/local")
    assert.equals("private", name_of("My.Package"))
  end)

  it("follows package source mapping first", function()
    config(TWO .. [[<packageSourceMapping>
      <packageSource key="nuget.org"><package pattern="*" /></packageSource>
      <packageSource key="private"><package pattern="My.*" /><package pattern="Exact" /></packageSource>
    </packageSourceMapping>]])
    assert.equals("private", name_of("My.Package"))
    assert.equals("private", name_of("exact"))
    assert.equals("nuget.org", name_of("Exactly"))
    -- Mapped to a feed that `sources` leaves out: not nuget.org's, whatever its `*` says
    assert.is_nil(name_of("My.Package", { "nuget.org" }))
  end)

  it("merges the config files, the nearest last", function()
    config(TWO, home .. "/.nuget/NuGet/NuGet.Config")
    config('<disabledPackageSources><add key="private" value="true" /></disabledPackageSources>')
    assert.equals("nuget.org", name_of("My.Package"))
    config('<packageSources><clear /><add key="other" value="' .. PRIVATE .. '" /></packageSources>')
    assert.equals("other", name_of("My.Package"))
    config(
      '<!-- <packageSources><clear /></packageSources> --><packageSources><remove key="nuget.org" /></packageSources>'
    )
    assert.equals("private", name_of("My.Package"))
  end)

  it("is unknown when a config file cannot be read", function()
    config(TWO, home .. "/.nuget/NuGet/NuGet.Config")
    write(root .. "/src/nuget.config", "<configuration><packageSources><clear />")
    feeds.clear_cache()
    downloaded("serilog", "4.0.0", "https://api.nuget.org/v3/index.json")
    assert.is_nil(name_of("Serilog"))
    assert.matches("src/nuget%.config$", (select(2, feeds.list(root .. "/src"))))
  end)

  it("is nuget.org before NuGet has written a config file, and never a lookalike of it", function()
    vim.fn.delete(home .. "/.nuget/NuGet", "rf")
    feeds.clear_cache()
    assert.is_true(feeds.of("Serilog", root .. "/src").nuget_org)
    config('<packageSources><clear /><add key="x" value="https://notnuget.org/v3/index.json" /></packageSources>')
    assert.is_false(feeds.of("Serilog", root .. "/src").nuget_org)
  end)

  it("is never asked for an id that is not one", function()
    config('<packageSources><add key="private" value="' .. PRIVATE .. '" /></packageSources>')
    for _, id in ipairs({ "", "..", "a/b", "a b", "a?b" }) do
      assert.is_nil(name_of(id), id)
    end
  end)
end)

describe("credentials", function()
  before_each(set_up)
  after_each(tear_down)

  local function credentials(text, element)
    element = element or "private"
    config(("%s<packageSourceCredentials><%s>%s</%s></packageSourceCredentials>"):format(TWO, element, text, element))
    return vim.iter((feeds.list(root .. "/src"))):find(function(feed)
      return not feed.nuget_org
    end)
  end

  it("are read in clear text or from an environment variable", function()
    local user = '<add key="Username" value="me" />'
    assert.equals("me:a&b", credentials(user .. '<add key="ClearTextPassword" value="a&amp;b" />').auth)
    local variable = user .. '<add key="ClearTextPassword" value="%FEED_TOKEN%" />'
    local feed = credentials(variable)
    assert.is_nil(feed.auth)
    assert.matches("FEED_TOKEN, which is not set", feed.auth_problem)
    vim.env.FEED_TOKEN = "t0ken"
    assert.equals("me:t0ken", credentials(variable).auth)
    vim.env["NuGetPackageSourceCredentials_private"] = "Username=you;Password=p=1"
    assert.equals("you:p=1", credentials(variable).auth)
  end)

  it("belong to a feed whose name XML cannot write", function()
    local add = '<add key="Username" value="me" /><add key="ClearTextPassword" value="x" />'
    config(
      '<packageSources><add key="My Feed" value="'
        .. PRIVATE
        .. '" /></packageSources><packageSourceCredentials><My_x0020_Feed>'
        .. add
        .. "</My_x0020_Feed></packageSourceCredentials>"
    )
    assert.equals("me:x", feeds.list(root .. "/src")[1].auth)
  end)

  it("that only NuGet can use are left alone, and said to be", function()
    local feed = credentials('<add key="Username" value="me" /><add key="Password" value="AQAA" />')
    assert.is_nil(feed.auth)
    assert.matches("encrypted", feed.auth_problem)
  end)
end)

describe("a private feed", function()
  local servers, requests, routes, base, other, system, commands

  --- An HTTP server on localhost: `respond(path, headers)` gives status, body and more headers.
  local function serve(respond)
    local server = uv.new_tcp()
    server:bind("127.0.0.1", 0)
    server:listen(16, function()
      local client = uv.new_tcp()
      server:accept(client)
      local received = ""
      client:read_start(function(_, chunk)
        received = received .. (chunk or "")
        if not chunk or not received:find("\r\n\r\n", 1, true) then
          return
        end
        client:read_stop()
        local status, body, extra = respond(received:match("^GET (%S+)"), received)
        client:write(
          ("HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n%s\r\n%s"):format(
            status,
            #body,
            extra or "",
            body
          ),
          function()
            client:close()
          end
        )
      end)
    end)
    table.insert(servers, server)
    return "http://127.0.0.1:" .. server:getsockname().port
  end

  -- me:s3"cr\et
  local AUTH = "Authorization: Basic " .. vim.base64.encode('me:s3"cr\\et')

  before_each(function()
    set_up()
    servers, requests, routes, commands = {}, {}, {}, {}
    other = serve(function(path, headers)
      table.insert(requests, { path = path, auth = headers:find("Authorization", 1, true) ~= nil, other = true })
      return 200, '{"versions":["9.0.0"]}'
    end)
    base = serve(function(path, headers)
      table.insert(requests, { path = path })
      if not headers:find(AUTH, 1, true) then
        return 401, ""
      end
      local r = routes[path]
      if not r then
        return 404, ""
      elseif r.redirect then
        return 302, "", "Location: " .. r.redirect .. "\r\n"
      end
      return 200, type(r) == "string" and r or vim.json.encode(r)
    end)
    routes["/index.json"] = {
      version = "3.0.0",
      resources = {
        -- With and without the final slash: feeds write both
        { ["@id"] = base .. "/old/", ["@type"] = "RegistrationsBaseUrl" },
        { ["@id"] = base .. "/meta/", ["@type"] = "RegistrationsBaseUrl/3.6.0" },
        { ["@id"] = base .. "/flat", ["@type"] = "PackageBaseAddress/3.0.0" },
      },
    }
    routes["/flat/my.package/index.json"] = { versions = { "1.0.0", "1.1.0", "2.0.0-beta" } }
    system = vim.system
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(cmd, ...)
      table.insert(commands, table.concat(cmd, " "))
      return system(cmd, ...)
    end
  end)

  after_each(function()
    vim.system = system
    for _, server in ipairs(servers) do
      server:close()
    end
    tear_down()
  end)

  local function feed(password)
    local source = ('<add key="private" value="%s/index.json" />'):format(base)
    local user = '<add key="Username" value="me" />'
    local secret = ('<add key="ClearTextPassword" value="%s" />'):format(password or "s3&quot;cr\\et")
    config(
      ("<packageSources>%s</packageSources>"):format(source)
        .. ("<packageSourceCredentials><private>%s%s</private></packageSourceCredentials>"):format(user, secret)
    )
    return feeds.of("My.Package", root .. "/src")
  end

  --- Call `fn(callback)` and return what the callback got.
  local function wait(fn)
    local out
    fn(function(...)
      out = { ... }
    end)
    assert.is_true(vim.wait(5000, function()
      return out ~= nil
    end, 5))
    return out[1], out[2]
  end

  local function latest(f, ids)
    local found, failed = {}, {}
    wait(function(done)
      fast.latest(ids or { "My.Package" }, {
        prerelease = false,
        concurrency = 4,
        feed_of = function()
          return f
        end,
        on_failed = function(id)
          table.insert(failed, id)
        end,
      }, function(id, version)
        found[id] = version
      end, function()
        done(true)
      end)
    end)
    return found, failed
  end

  it("answers with its credentials, which no command line shows", function()
    local found, failed = latest(feed(), { "My.Package", "Not.There", "My.Package2" })
    assert.same({ ["My.Package"] = "1.1.0" }, found)
    assert.same({}, failed)
    local indexes = vim.tbl_filter(function(r)
      return r.path == "/index.json"
    end, requests)
    assert.equals(1, #indexes, "its service index is asked once")
    for _, command in ipairs(commands) do
      assert.is_nil(command:find("cr\\et", 1, true))
      assert.is_nil(command:find("nuget.org", 1, true))
    end
  end)

  it("that refuses them is not a failure to warn about, and is not asked about each package", function()
    local found, failed = latest(feed("wrong"), { "My.Package", "My.Other" })
    assert.same({}, found)
    assert.same({}, failed)
    assert.equals(1, #requests)
    assert.matches("refused its credentials", (wait(function(done)
      feeds.probe(feed("wrong"), function(why)
        done(why or "")
      end)
    end)))
  end)

  it("keeps its credentials from any other host", function()
    routes["/flat/my.package/index.json"] = { redirect = other .. "/moved" }
    assert.same({ ["My.Package"] = "9.0.0" }, (latest(feed())))
    routes["/index.json"].resources[3]["@id"] = other .. "/flat/"
    assert.same({ ["My.Package"] = "9.0.0" }, (latest(feed())))
    local elsewhere = vim.tbl_filter(function(r)
      return r.other
    end, requests)
    assert.equals(2, #elsewhere)
    assert.is_false(elsewhere[1].auth or elsewhere[2].auth)
  end)

  local function metadata(f, version)
    return wait(function(done)
      registry.fetch("My.Package", version, function(meta, failed)
        done(meta or false, failed)
      end, f)
    end)
  end

  it("gives the metadata of a version, from the index or from the page it links", function()
    routes["/meta/my.package/index.json"] = {
      items = {
        {
          lower = "1.0.0",
          upper = "1.1.0",
          items = {
            { catalogEntry = { id = "My.Package", version = "1.0.0", description = "First" } },
            {
              listed = false,
              catalogEntry = {
                id = "My.Package",
                version = "1.1.0+build",
                description = "Second",
                authors = { "A", "B" },
              },
            },
          },
        },
        { ["@id"] = base .. "/meta/my.package/page2.json", lower = "2.0.0-beta", upper = "2.0.0-beta" },
      },
    }
    routes["/meta/my.package/page2.json"] =
      { items = { { catalogEntry = { id = "My.Package", version = "2.0.0-beta", description = "Third" } } } }
    local f = feed()
    local second = metadata(f, "1.1.0")
    assert.equals("Second", second.description)
    assert.equals("A, B", second.authors)
    assert.is_false(second.listed)
    assert.equals("Third", metadata(f, "2.0.0-beta").description)
    local missing, failed = metadata(f, "3.0.0")
    assert.is_false(missing)
    assert.is_false(failed)
  end)

  it("answering nonsense is a failure, not an error", function()
    routes["/meta/my.package/index.json"] = { items = { { items = { 5 } } } }
    local meta, failed = metadata(feed(), "1.0.0")
    assert.is_false(meta)
    assert.is_true(failed)
    routes["/index.json"] = "<html>"
    feeds.clear_cache()
    assert.same({ "My.Package" }, (select(2, latest(feed()))))
  end)

  it("gives the release notes, and no nuget.org page for them", function()
    local function notes(to)
      return wait(function(done)
        changes.fetch("My.Package", "1.0.0", to, done, feed())
      end)
    end
    routes["/flat/my.package/1.1.0/my.package.nuspec"] =
      "<package><releaseNotes>https://example.com/notes</releaseNotes></package>"
    routes["/flat/my.package/1.2.0/my.package.nuspec"] = "<package><releaseNotes>Fixed things</releaseNotes></package>"
    assert.equals("https://example.com/notes", notes("1.1.0").notes_url)
    assert.is_nil(notes("1.2.0").notes_url)
  end)

  it("is reported by :checkhealth, by name only", function()
    local said = {}
    local health = vim.health
    vim.health = setmetatable({}, {
      __index = function(_, level)
        return function(msg)
          table.insert(said, level .. " " .. msg)
        end
      end,
    })
    local cwd = vim.fn.getcwd()
    vim.cmd.cd(root .. "/src")
    local function check(password)
      said = {}
      feed(password)
      nuget_health.check_feeds(nuget.config)
      return table.concat(said, "\n")
    end
    local good, bad = check(), check("wrong")
    vim.cmd.cd(cwd)
    vim.health = health
    assert.equals("ok Feed private: asked directly", good)
    assert.equals("warn Feed private is not asked directly: the feed refused its credentials", bad)
  end)

  it("that cannot be told is not asked anything", function()
    assert.is_nil((wait(function(done)
      registry.fetch("My.Package", "1.0.0", done, nil)
    end)))
    assert.same({}, (wait(function(done)
      changes.fetch("My.Package", "1.0.0", "1.1.0", done, nil)
    end)))
    latest(nil)
    assert.same({}, commands)
  end)
end)
