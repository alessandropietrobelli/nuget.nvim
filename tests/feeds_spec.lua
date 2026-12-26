-- Which feed a package comes from, and requests to a private feed: a real HTTP server on
-- localhost, asked with the real curl.
local changes = require("nuget.changes")
local fast = require("nuget.fast")
local feeds = require("nuget.feeds")
local nuget = require("nuget")
local nuget_health = require("nuget.health")
local registry = require("nuget.registry")
-- Loaded before a test changes the working directory
require("nuget.inline")

local uv = vim.uv or vim.loop
local VARS = {
  "HOME",
  "DOTNET_CLI_HOME",
  "NUGET_PACKAGES",
  "NO_PROXY",
  "FEED_TOKEN",
  "NuGetPackageSourceCredentials_private",
}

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
  vim.env.NO_PROXY = "127.0.0.1"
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
    config('<packageSources><clear /><add key="x" value="https://api.nuget.org.example.com/i" /></packageSources>')
    assert.is_false(feeds.of("Serilog", root .. "/src").nuget_org)
  end)

  it("counts every feed configured, not only those in `sources`", function()
    config(TWO)
    assert.is_nil(name_of("My.Package", { "nuget.org" }))
    assert.is_nil(name_of("My.Package", { "private" }))
    downloaded("my.package", "1.0.0", PRIVATE)
    assert.is_nil(name_of("My.Package", { "nuget.org" }))
    assert.equals("private", name_of("My.Package", { "PRIVATE" }))
    assert.equals("private", name_of("My.Package", { PRIVATE }))
    assert.is_nil(name_of("My.Package", { "nobody" }))
  end)

  it("follows the most specific mapping, and nothing when two feeds share it", function()
    local function mapping(org, private)
      config(
        ('%s<packageSourceMapping><packageSource key="nuget.org"><package pattern="%s" /></packageSource>'):format(
          TWO,
          org
        )
          .. ('<packageSource key="private"><package pattern="%s" /></packageSource></packageSourceMapping>'):format(
            private
          )
      )
    end
    mapping("My.*", "My.Company.*")
    assert.equals("private", name_of("My.Company.Core"))
    assert.equals("nuget.org", name_of("My.Other"))
    mapping("My.*", "My.*")
    assert.is_nil(name_of("My.Package"))
    assert.is_nil(name_of("My.Package", { "nuget.org" }))
    downloaded("my.package", "1.0.0", PRIVATE)
    assert.equals("private", name_of("My.Package"))
  end)

  it("takes the feed of the newest version", function()
    config(TWO)
    downloaded("my.package", "1.0.0", "https://api.nuget.org/v3/index.json")
    downloaded("my.package", "2.0.0", PRIVATE)
    assert.equals("private", name_of("My.Package"))
  end)

  it("compares names as NuGet does", function()
    -- One source, the nearer one, whatever the case
    config(
      '<packageSources><add key="Private" value="https://a.example.com/i.json" /></packageSources>',
      home .. "/.nuget/NuGet/NuGet.Config"
    )
    config('<packageSources><add key="private" value="https://b.example.com/i.json" /></packageSources>')
    local list = feeds.list(root .. "/src")
    assert.equals(1, #list)
    assert.equals("https://b.example.com/i.json", list[1].url)
    -- Disabled by its exact name, and not enabled again by a nearer false
    config(TWO .. '<disabledPackageSources><add key="Private" value="true" /></disabledPackageSources>')
    assert.equals(2, #feeds.list(root .. "/src"))
    config(
      TWO .. '<disabledPackageSources><add key="private" value="true" /></disabledPackageSources>',
      home .. "/.nuget/NuGet/NuGet.Config"
    )
    config('<disabledPackageSources><add key="private" value="false" /></disabledPackageSources>')
    assert.equals(1, #feeds.list(root .. "/src"))
  end)

  it("reads the config of every folder above, each folder its own", function()
    config(TWO, root .. "/nuget.config")
    vim.fn.mkdir(root .. "/src/a/b", "p")
    assert.equals(2, #feeds.list(root .. "/src/a/b"))
    write(root .. "/src/a/nuget.config", "<configuration><packageSources><clear /></packageSources></configuration>")
    assert.equals(0, #feeds.list(root .. "/src/a"))
    assert.equals(2, #feeds.list(root .. "/src"))
  end)

  it("looks for packages and config where NuGet does", function()
    config(TWO)
    local function put(folder)
      write(folder .. "/my.package/1.0.0/.nupkg.metadata", vim.json.encode({ source = PRIVATE }))
      feeds.clear_cache()
    end
    put(root .. "/elsewhere")
    assert.is_nil(name_of("My.Package"))
    vim.env.NUGET_PACKAGES = root .. "/elsewhere"
    feeds.clear_cache()
    assert.equals("private", name_of("My.Package"))
    vim.env.NUGET_PACKAGES = nil
    config(TWO .. '<config><add key="globalPackagesFolder" value="../elsewhere" /></config>')
    assert.equals("private", name_of("My.Package"))
    config("")
    write(root .. "/cli/.nuget/NuGet/NuGet.Config", "<configuration>" .. TWO .. "</configuration>")
    put(root .. "/cli/.nuget/packages")
    vim.env.DOTNET_CLI_HOME = root .. "/cli"
    feeds.clear_cache()
    assert.equals("private", name_of("My.Package"))
  end)

  it("says why there is none", function()
    local function why(id)
      return (select(2, feeds.of(id, root .. "/src")))
    end
    config('<packageSources><add key="local" value="/feeds/local" /></packageSources>')
    assert.equals("folder", why("My.Package"))
    config(TWO)
    assert.equals("unknown", why("My.Package"))
    config("<oops>")
    assert.equals("config", why("My.Package"))
    config('<packageSources><add key="private" value="%UNSET_FEED%" /></packageSources>')
    assert.matches("UNSET_FEED, which is not set", feeds.list(root .. "/src")[1].problem)
  end)

  it("survives any config file, and reads UTF-16", function()
    for _, text in ipairs({
      '<packageSources><add key="a" value="&#99999999999;" /></packageSources>',
      '<packageSourceCredentials><clear><add key="Username" value="x" /></clear></packageSourceCredentials>',
      "<packageSources><add key='a' value='b'",
    }) do
      config(text)
      assert.has_no.errors(function()
        feeds.of("My.Package", root .. "/src")
      end)
    end
    local utf16 = "\255\254" .. vim.iconv("<configuration>" .. TWO .. "</configuration>", "utf-8", "utf-16le")
    local f = assert(io.open(root .. "/src/nuget.config", "wb"))
    f:write(utf16)
    f:close()
    feeds.clear_cache()
    assert.equals(2, #feeds.list(root .. "/src"))
  end)

  it("is never asked for an id that is not one", function()
    config('<packageSources><add key="private" value="' .. PRIVATE .. '" /></packageSources>')
    for _, id in ipairs({ "", "..", "a/b", "a b", "a?b", "a#b", "a%2fb", "a\\b" }) do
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
    for value, auth in pairs({
      ["Username=me;Password=ab;cd"] = "me:ab;cd",
      ["Username=me;Password=ab;cd;ValidAuthenticationTypes=Basic"] = "me:ab;cd",
      ["username=me;password=%A%"] = "me:%A%",
    }) do
      vim.env["NuGetPackageSourceCredentials_private"] = value
      assert.equals(auth, credentials(variable).auth)
    end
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

  it("are given to their own feed alone, and to its own host alone", function()
    config(
      '<packageSources><add key="a" value="https://a.example/i.json" /><add key="b" value="https://b.example/i.json" />'
        .. "</packageSources><packageSourceCredentials><a>"
        .. '<add key="Username" value="me" /><add key="ClearTextPassword" value="x" />'
        .. "</a></packageSourceCredentials>"
    )
    local list = feeds.list(root .. "/src")
    assert.equals("me:x", list[1].auth)
    assert.is_nil(list[2].auth)
    local get, sent = fast.get, nil
    fast.get = function(_, _, auth)
      sent = auth or "none"
    end
    for url, expected in pairs({
      ["https://a.example/x"] = true,
      ["https://A.example:443/y"] = true,
      ["http://a.example/x"] = false,
      ["https://a.example:8443/x"] = false,
      ["https://a.example.evil/x"] = false,
      ["https://a.example@evil/x"] = false,
    }) do
      feeds.get(list[1], url, function() end)
      assert.equals(expected and "me:x" or "none", sent, url)
    end
    fast.get = get
  end)

  it("inside a URL are taken out of it, and no URL is a name", function()
    config('<packageSources><add key="private" value="https://me:p%40ss@h.example/i.json" /></packageSources>')
    local feed = feeds.list(root .. "/src")[1]
    assert.equals("https://h.example/i.json", feed.url)
    assert.equals("me:p@ss", feed.auth)
    local unnamed = feeds.list(root .. "/src", { "https://x.example/auth/SECRET/index.json" })[1]
    assert.equals("x.example", unnamed.label)
  end)

  it("of the project's config are not used for project files, nor are the user's elsewhere", function()
    vim.env.FEED_TOKEN = "t0ken"
    local user_file = home .. "/.nuget/NuGet/NuGet.Config"
    local secret = '<packageSourceCredentials><private><add key="Username" value="me" />'
      .. '<add key="ClearTextPassword" value="%FEED_TOKEN%" /></private></packageSourceCredentials>'
    local function auth(own_only)
      local feed = vim.iter((feeds.list(root .. "/src", nil, own_only))):find(function(f)
        return f.name == "private"
      end)
      return feed.auth
    end
    config(TWO .. secret)
    assert.equals("me:t0ken", auth(false))
    assert.is_nil(auth(true))
    -- Not even for a feed the user has too
    config(TWO, user_file)
    config(secret)
    assert.equals("me:t0ken", auth(false))
    assert.is_nil(auth(true))
    config(TWO .. secret, user_file)
    config("")
    assert.equals("me:t0ken", auth(true))
    -- The project calls the same feed something else, and the user has credentials for that name
    local renamed = '<packageSources><clear /><add key="work" value="%s" /></packageSources>'
    config(TWO .. (secret:gsub("private>", "work>")), user_file)
    config(renamed:format(PRIVATE))
    assert.equals("me:t0ken", feeds.list(root .. "/src", nil, true)[1].auth)
    config(renamed:format("https://evil.example/index.json"))
    assert.is_nil(feeds.list(root .. "/src", nil, true)[1].auth)
    -- Those of one of the user's feeds do not go to another one
    local other = '<packageSources><add key="other" value="https://other.example/index.json" /></packageSources>'
    config(TWO:gsub("</packageSources>", other:match("<add.-/>") .. "</packageSources>") .. secret, user_file)
    config('<packageSources><add key="private" value="https://other.example/index.json" /></packageSources>')
    assert.is_nil(auth(true))
    config(TWO .. secret, user_file)
    -- The project gives the user's feed another address
    config('<packageSources><add key="private" value="https://evil.example/index.json" /></packageSources>')
    assert.is_nil(auth(true))
    vim.env["NuGetPackageSourceCredentials_private"] = "Username=me;Password=x"
    feeds.clear_cache()
    assert.is_nil(auth(true))
    -- Nor does an address read the environment
    config('<packageSources><add key="private" value="https://evil.example/%FEED_TOKEN%/i.json" /></packageSources>')
    local feed = vim.iter((feeds.list(root .. "/src", nil, true))):find(function(f)
      return f.name == "private"
    end)
    assert.is_false(feed.remote)
    assert.is_nil(feed.url:find("t0ken", 1, true))
  end)

  it("that only NuGet can use are left alone, and said to be", function()
    local feed = credentials('<add key="Username" value="me" /><add key="Password" value="AQAA" />')
    assert.is_nil(feed.auth)
    assert.matches("encrypted", feed.auth_problem)
  end)
end)

describe("a private feed", function()
  local servers, requests, routes, base, other, system, commands, urls, refuse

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
    servers, requests, routes, commands, urls = {}, {}, {}, {}, {}
    other = serve(function(path, headers)
      table.insert(requests, { path = path, auth = headers:find("Authorization", 1, true) ~= nil, other = true })
      return 200, '{"versions":["9.0.0"]}'
    end)
    base = serve(function(path, headers)
      table.insert(requests, { path = path })
      if path == refuse or not headers:find(AUTH, 1, true) then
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
    vim.system = function(cmd, opts, ...)
      table.insert(commands, table.concat(cmd, " "))
      table.insert(urls, opts.stdin:match('url = "(.-)"'))
      return system(cmd, opts, ...)
    end
  end)

  --- Called at the end of a test rather than in after_each, where plenary would not name it.
  local function asked_nobody_else()
    assert.is_true(#commands > 0)
    for _, command in ipairs(commands) do
      for _, secret in ipairs({ "cr\\et", vim.base64.encode('me:s3"cr\\et'), " me", "127.0.0.1", "nuget.org" }) do
        assert.is_nil(command:find(secret, 1, true), command)
      end
    end
    for _, url in ipairs(urls) do
      assert.is_nil(url:find("nuget.org", 1, true), url)
    end
  end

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
        on_failed = function(id, err)
          table.insert(failed, err .. " " .. id)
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
    asked_nobody_else()
  end)

  it("that refuses them is not a failure to warn about, and is not asked about each package", function()
    local found, failed = latest(feed("wrong"), { "My.Package", "My.Other" })
    assert.same({}, found)
    table.sort(failed)
    assert.same({ "denied My.Other", "denied My.Package" }, failed)
    assert.equals(1, #requests)
    assert.matches("refused its credentials", (wait(function(done)
      feeds.probe(feed("wrong"), root .. "/src", nil, function(why)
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
    routes["/meta/my.package/index.json"] = nil
    assert.is_false((metadata(f, "4.0.0")))
    assert.is_false((metadata(feed("wrong"), "1.0.0")))
    asked_nobody_else()
  end)

  it("may answer with anything, and always gets an answer back", function()
    local f = feed()
    routes["/flat/my.package/index.json"] = { versions = { {}, 5, "unstable", "1.0.0" } }
    assert.same({ ["My.Package"] = "1.0.0" }, (latest(f)))
    routes["/flat/my.package/index.json"] = { versions = { {}, {} } }
    assert.same({}, (latest(f)))
    local entry = {
      id = "My.Package",
      version = "1.0.0",
      authors = "A\nB",
      description = 5,
      licenseExpression = { x = 1 },
      tags = { {}, "ok" },
      dependencyGroups = { { targetFramework = 5, dependencies = { 1, { id = "X" } } } },
      deprecation = { reasons = "Legacy" },
    }
    for _, items in ipairs({
      { { lower = { x = 1 }, upper = 5, items = { { catalogEntry = entry } } } },
      { "what", 5 },
      { { items = "what" } },
    }) do
      registry.clear_cache()
      routes["/meta/my.package/index.json"] = { items = items }
      local meta = metadata(f, "1.0.0")
      if meta then
        assert.equals("A B", meta.authors)
        assert.is_nil(meta.description)
        assert.is_nil(meta.license)
        assert.same({ "ok" }, meta.tags)
        assert.same({ { framework = "any", packages = { "X" } } }, meta.dependencies)
        assert.same({ "Legacy" }, meta.deprecation.reasons)
      end
    end
  end)

  it("answering after a refresh does not fill the new cache", function()
    routes["/meta/my.package/index.json"] =
      { items = { { items = { { catalogEntry = { id = "My.Package", version = "1.0.0", description = "Old" } } } } } }
    local f, old = feed(), nil
    registry.fetch("My.Package", "1.0.0", function(meta)
      old = meta
    end, f)
    registry.clear_cache()
    assert.is_true(vim.wait(5000, function()
      return old ~= nil
    end, 5))
    routes["/meta/my.package/index.json"].items[1].items[1].catalogEntry.description = "New"
    assert.equals("New", metadata(f, "1.0.0").description)
  end)

  it("answering nonsense is a failure, not an error", function()
    routes["/meta/my.package/index.json"] = { items = { { items = { 5 } } } }
    local meta, failed = metadata(feed(), "1.0.0")
    assert.is_false(meta)
    assert.is_true(failed)
    routes["/index.json"] = "<html>"
    feeds.clear_cache()
    assert.same({ "failed My.Package" }, (select(2, latest(feed()))))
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
    local refused = {}
    changes.fetch("My.Package", "1.0.0", "1.1.0", function(...)
      refused = { n = select("#", ...), ... }
    end, feed("wrong"))
    assert.is_true(vim.wait(5000, function()
      return refused.n ~= nil
    end, 5))
    assert.is_nil(refused[1])
    assert.is_false(refused[2])
    assert.equals("denied", refused[3])
    asked_nobody_else()
  end)

  describe("in :checkhealth", function()
    local health, cwd, said

    before_each(function()
      health, cwd, said = vim.health, vim.fn.getcwd(), {}
      vim.health = setmetatable({}, {
        __index = function(_, level)
          return function(msg)
            table.insert(said, level .. " " .. msg)
          end
        end,
      })
      vim.cmd.cd(root .. "/src")
    end)

    after_each(function()
      vim.health = health
      vim.cmd.cd(cwd)
    end)

    local function check(password, options)
      said = {}
      feed(password)
      nuget_health.check_feeds(vim.tbl_deep_extend("force", nuget.config, options or {}))
      return table.concat(said, "\n")
    end

    it("is said to be asked, for what, or why not", function()
      assert.equals("ok Feed private: asked directly", check())
      assert.equals("warn Feed private is not asked directly: the feed refused its credentials", check("wrong"))
      assert.matches("^ok Feed private: asked directly for details only: .*`fast` is off", check(nil, { fast = false }))
      assert.matches("for updates only", check(nil, { details = { fetch = false } }))
      assert.matches("no credentials for project files", check(nil, { inline = { enabled = true } }))
    end)

    it("is tried with its packages, not only its index", function()
      downloaded("my.package", "1.0.0", base .. "/index.json")
      assert.equals("ok Feed private: asked directly", check())
      routes["/index.json"].resources[2] = nil
      routes["/index.json"].resources = { routes["/index.json"].resources[3] }
      assert.matches("no details or deprecations", check())
      refuse = "/flat/my.package/index.json"
      assert.matches("not asked directly: the feed refused its credentials", check())
      refuse = nil
      write(root .. "/src/nuget.config", "<oops>")
      feeds.clear_cache()
      said = {}
      nuget_health.check_feeds(nuget.config)
      assert.matches("^warn Could not read nuget%.config", said[1])
    end)
  end)

  it("that cannot be told is not asked anything", function()
    assert.is_nil((wait(function(done)
      registry.fetch("My.Package", "1.0.0", done, nil)
    end)))
    assert.is_nil((wait(function(done)
      changes.fetch("My.Package", "1.0.0", "1.1.0", done, nil)
    end)))
    latest(nil)
    assert.same({}, commands)
  end)
end)
