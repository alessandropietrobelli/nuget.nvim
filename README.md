# nuget.nvim

A NuGet package manager for Neovim: one floating window, four tabs, the whole solution at once.

<!-- panvimdoc-ignore-start -->

![nuget.nvim on the jellyfin solution: the installed packages with their details, a filter,
updating Polly in Directory.Packages.props, searching for Bogus and installing it in one project](assets/demo.gif)

<sub>Recorded on a [jellyfin](https://github.com/jellyfin/jellyfin) checkout — 41 projects,
central package management. The demo is a script: [`assets/demo.tape`](assets/demo.tape).</sub>

jellyfin has nothing to flag.

<!-- panvimdoc-ignore-end -->

On a solution that does, the list says so — a vulnerable package, an outdated one referenced at
different versions across projects, a deprecated one:

```
Microsoft.Azure.Storage.Blob 11.2.3  deprecated
Newtonsoft.Json              13.0.1, 12.0.1 ↑ 13.0.4 major · 12.0.3 patch  High ≠
Serilog                      3.0.0, 2.10.0 ↑ 4.4.0 major · 2.12.0 minor ≠
```

- **Browse** — search every configured feed as you type, see the details, install into the
  projects you pick, at the version you pick
- **Installed** — every package of the solution with its versions per project, a newer version
  when there is one, vulnerabilities, deprecations, and the vulnerable packages that only come in
  transitively
- **Updates** — what can be updated, vulnerable packages first, each update labelled patch, minor
  or major, with the highest on the same major next to a major one; update one, the
  marked ones, or all of them, optionally only within the major or minor version
- **Consolidate** — packages referenced at different versions across projects, and which project
  has which; bring them to one version
- **Wherever the version is written** — in the project, in `Directory.Packages.props` (central
  package management, updated once for every project), as a `VersionOverride`, in
  `Directory.Build.props`, or as a `GlobalPackageReference`. The details pane says which, and
  changing a shared version asks first when it also affects projects you did not pick
- **Details** — description, license, authors, release date, project site, dependencies for the
  frameworks you target, advisories with links, deprecation with its suggested replacement; for a
  package with a newer version, its release notes and the comparison on GitHub between the two versions
- **In project files** — optionally, the latest version, vulnerabilities and deprecation at the
  end of each package line of a `.csproj`, `.fsproj`, `.vbproj` or `Directory.*.props` /
  `.targets`, and the package under the cursor updated right there
- **Private feeds** — GitHub Packages, ProGet, BaGet and other NuGet V3 feeds get the same details
  and quick update checks, with the credentials in your `NuGet.Config`; each package is asked about
  only on the feed it comes from, see [Private feeds](#private-feeds)

## How it works

The package list, searching, installing, updating and removing go through the `dotnet` CLI —
`dotnet list package`, `dotnet package search`, `dotnet add` / `remove package` — so
`nuget.config`, private feeds and their credentials behave exactly as they do in a terminal, and
central package management is handled by the SDK itself. Only the quick checks and the details read
`nuget.config` themselves: see [Private feeds](#private-feeds).

The one exception is what the SDK refuses to edit: package items in `Directory.Build.props` and
`GlobalPackageReference` (`dotnet add` fails with *"Cannot edit items in imported files"*). For
those, nuget.nvim changes the version or removes the item in the file itself — only that value
or that element, leaving formatting and comments alone — and runs `dotnet restore` afterwards. A
version that is an MSBuild property (`Version="$(SerilogVersion)"`) is never overwritten: you are
told to change the property instead.

On a large solution `dotnet list package --outdated` takes minutes and `--vulnerable` can take much
longer. So once the package list is in, nuget.nvim asks each package's feed directly — nuget.org or
a private one, see [Private feeds](#private-feeds) — which answers in seconds:

- **newer versions** from the package's version list
- **vulnerabilities** from nuget.org's vulnerability database — the one NuGet audit itself uses —
  checked against every resolved version, transitive ones included
- **deprecations** from each installed version's metadata

`dotnet list package --outdated` keeps running in the background and has the last word: it asks
every feed by NuGet's own rules, and it is the only way to see newer versions on a feed that cannot
be asked directly. The header says when it is still at it.

For the selected package, when it has an update, the details also read its release notes from
its feed and, with `git ls-remote`, the tags of its GitHub repository. `details.fetch = false`
turns both off.

## Requirements

- Neovim 0.10+
- .NET SDK 8.0.200+ (`dotnet package search`)
- `curl`, for the quick checks and the details pane — optional, everything else works
  without it, just slower
- `git`, to compare two versions on GitHub — optional
- A Nerd Font for the default icons, or set your own (see `icons` below)

`:checkhealth nuget` checks all of the above but the font.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "alessandropietrobelli/nuget.nvim",
  -- Startup only defines :Nuget; everything else loads when the window opens. Loading it
  -- lazily would also hide :checkhealth nuget until the first :Nuget.
  lazy = false,
  opts = {},
  keys = {
    { "<leader>cN", "<cmd>Nuget<cr>", desc = "NuGet packages" },
    { "<leader>cU", "<cmd>Nuget updates<cr>", desc = "NuGet updates" },
  },
}
```

## Usage

| Command | |
|---|---|
| `:Nuget` | Open on the default tab |
| `:Nuget browse` / `installed` / `updates` / `consolidate` | Open on that tab |
| `:Nuget <query>` | Open Browse and search for `query` |
| `:Nuget update` / `version` | In a project file: update the package under the cursor, or pick its version (not to be confused with `:Nuget updates`, the tab) |
| `:Nuget inline` | Show or hide the versions in project files |

The solution is the `.sln` / `.slnx` in the current directory or the closest parent (you are asked
when there are several). Without one, the projects below the current directory are managed.

### Keys

| Key | |
|---|---|
| `1`–`4`, `<Tab>` / `<S-Tab>` | Switch tab |
| `/` | Search (Browse) or filter by id (other tabs); `⏎` or `<Esc>` back to the list |
| `⏎` | The obvious action: install (Browse), a menu (Installed), update (Updates: when the latest is a major update, a choice between it and the highest on the same major, or a version to pick when the versions are not known), consolidate (Consolidate) |
| `i` | Install in projects — or add an installed package to more projects |
| `u` | Update to the latest version |
| `U` | Update the marked packages, or all of them (Updates) |
| `<Space>` | Mark for `U` (Updates) |
| `b` | Limit `U` to updates within the major version, then the minor version, then none again (Updates) |
| `v` | Pick a version — to install, update, downgrade or consolidate on |
| `d` | Remove from projects |
| `]` | More search results |
| `p` | Include / exclude prerelease versions |
| `r` | Refresh |
| `o` / `O` / `a` | Open on nuget.org (packages from there) / the project site / the advisory |
| `c` | What changed in an installed package's update: open the release notes, or the comparison on GitHub with the installed version (the lowest, when projects differ) |
| `J` / `K` | Scroll the details |
| `?` | All keys |
| `q` / `<Esc>` | Close |

An update is labelled by the biggest jump it makes in any project: Newtonsoft.Json at 12.0.1 in
one project and 13.0.1 in another is a major update to 13.0.4. Under a limit, set with `b` or
`updates.max_bump`, `U` takes each project to the highest version the limit allows from the one
it is at: within the major version, the first goes to the highest 12.x and the second to 13.0.4.
Packages the limit allows nothing for are skipped and dimmed in the list. The confirmation groups
the updates as patch, minor and major, and names what it skips, the packages whose versions could
not be fetched, and those whose version cannot be read (a `$(Property)`, labelled `?`). The
versions come from the package's feed, leaving out the ones their authors unlisted; when it cannot
be asked directly, `U` asks the feeds first with `dotnet package search`. The highest version on the
same major shows once the versions are known.

`U` leaves alone, and names, the versions that are there on purpose: a pin (`[12.0.1]`), a range, a
floating version (`1.*`), or a different version per target framework. `u` asks before replacing one;
for a project with a version per framework, the change is made in all of them.

Choosing projects opens a checklist: `<Space>` toggles, `a` toggles all, `⏎` confirms, `q` cancels.
Changes run one at a time, with progress in the header, and the window reloads when they are done.

### In project files

With `inline.enabled = true` (or `:Nuget inline` for the session), `.csproj`, `.fsproj`,
`.vbproj`, `Directory.Packages.props`, `Directory.Build.props` and `Directory.Build.targets` show
at the end of each package line what the window would say about it. This needs curl, `fast`, and
nuget.org among `sources`; `:Nuget inline` and `:checkhealth nuget` say when one is missing.

```
<PackageReference Include="Newtonsoft.Json" Version="12.0.1" />  ↑ 13.0.4 major · 12.0.3 patch  High
<PackageReference Include="Serilog" Version="2.10.0" />  ↑ 4.4.0 major · 2.12.0 minor
<PackageReference Include="Microsoft.Azure.Storage.Blob" Version="11.2.3" />  deprecated
```

The answers come from each package's feed in a second or two and are kept for the session; opening a
file never runs `dotnet list package`. When a feed cannot be reached you are told once, and it is
asked again when the file changes or is saved; `:Nuget inline` twice, or `r` in the window, asks
again about everything.

- A package that is up to date, not vulnerable and not deprecated shows nothing.
- A prerelease is compared with the prereleases too; other versions only with releases, unless
  `prerelease` is on.
- A range shows the latest version when it falls outside it. A floating version (`1.*`) and a
  version written as a `$(Property)` show nothing.
- A `PackageReference` without a version, under central package management, shows what its
  `PackageVersion` says, followed by the central icon when there is something to show.

`:Nuget update` updates the package under the cursor to its latest version, asking between it,
the highest on the same major and the full list when it is a major update; a range or a floating
version is replaced with the latest version after asking. `:Nuget version` picks one from the
list. The version is changed in the buffer, where it is written: undo it with `u`, and it applies
once you save. On a reference whose version is in `Directory.Packages.props`, both go to that
line. `inline.keys` maps them in those buffers.

### Lua API

```lua
require("nuget").open({ tab = "updates" })
require("nuget").open({ query = "Serilog" })               -- search
require("nuget").open({ project = "src/Api/Api.csproj" })  -- preselect it when installing
require("nuget").open({ solution = "path/to/Other.sln" })
require("nuget").open({ package = "Serilog" })             -- on that package, in Installed
```

After every change it makes (install, update, remove), nuget.nvim fires `User NugetPackagesChanged`,
with the solution or folder it manages in `data.target`. A plugin that shows project files can
listen for it and read them again — the changes are made by `dotnet`, outside any buffer:

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "NugetPackagesChanged",
  callback = function(ev)
    print("packages changed in " .. ev.data.target)
  end,
})
```

### Private feeds

The quick checks, the details and the versions in project files ask one feed about each package,
the one it comes from: they do not send the id of a private package to nuget.org. `dotnet` itself
still asks the feeds as it does in a terminal; `packageSourceMapping` limits which ones it asks
about a package. The feed is, in this order:

1. the one `packageSourceMapping` gives it to in `nuget.config`
2. the one it was downloaded from, which NuGet notes in the global packages folder
3. the only one there is, when just one is configured (folders count) and the package was not
   downloaded from somewhere else

When none of these says, as for a package not restored yet, nothing is asked: newer versions come
from `dotnet`, and there are no details, release notes or versions in project files.

A feed needs to speak the NuGet V3 protocol, as GitHub Packages, ProGet and BaGet do. If it is
private, its credentials are read from `packageSourceCredentials`, in clear text or from an
environment variable:

```xml
<packageSourceCredentials>
  <my-feed>
    <add key="Username" value="me" />
    <add key="ClearTextPassword" value="%MY_FEED_TOKEN%" />
  </my-feed>
</packageSourceCredentials>
```

They are sent only to the feed's own host, are never shown, and stay off the command line. The
variable `NuGetPackageSourceCredentials_my-feed`, set to `Username=me;Password=…`, works too and
comes first. Credential providers (Azure Artifacts), encrypted passwords and anything but basic
authentication are not used: packages from those feeds keep going through `dotnet` alone.

Project files are stricter, because opening a file should be safe in a repository you have not
looked at: there, only the credentials in your own `NuGet.Config` are used, and only for feeds
whose address that file lists too, under any name. Those in the repository's `nuget.config` are
used in the window alone.

If you set `sources`, keep nuget.org among them: without it the quick checks are off for every
feed. Its vulnerability database is always downloaded whole, so no package id is sent for it.

`:checkhealth nuget` says which feeds are asked directly and why the others are not. After fixing
credentials, press `r` in the window.

## Configuration

Defaults:

```lua
require("nuget").setup({
  -- Solution or project to manage; nil finds the solution next to the current directory
  -- (asking when there are several) or, without one, the projects below it.
  solution = nil,
  -- Tab shown when the window opens: "browse" | "installed" | "updates" | "consolidate"
  default_tab = "installed",
  -- Include prerelease versions in search and update checks (toggle with `p`)
  prerelease = false,
  -- Package sources (names or URLs from nuget.config) to use; nil uses all of them
  sources = nil,
  -- Answer "is there a newer version / is it vulnerable / is it deprecated" from the feeds in
  -- seconds (needs curl). Without it the dotnet reports below are the only source, and on a
  -- large solution they take minutes.
  fast = true,
  -- Requests to the feeds in flight at once
  fast_concurrency = 12,
  -- dotnet reports that also run in the background and override the quick answers.
  -- `outdated` is the only way to see newer versions on a feed that cannot be asked directly.
  -- `vulnerable` and `deprecated` add little for the other feeds and can take minutes; they are
  -- forced on when `fast` is off or unavailable.
  verify = {
    outdated = true,
    vulnerable = false,
    deprecated = false,
  },
  updates = {
    -- The biggest update `U` makes: "major" updates everything to its latest version, "minor"
    -- keeps each project on its major version, "patch" also on its minor one. A package with
    -- nothing within the limit is skipped. Change it for the session with `b` (Updates tab).
    max_bump = "major",
  },
  inline = {
    -- Show the latest version, vulnerabilities and deprecation at the end of each package line
    -- in project files and Directory.*.props, from the feeds (needs curl, `fast`, and nuget.org
    -- among `sources`). Toggle it for the session with `:Nuget inline`.
    enabled = false,
    -- Keys, local to those buffers, for `:Nuget update` and `:Nuget version` on the package
    -- under the cursor, e.g. "<leader>nu" and "<leader>nv"
    keys = { update = nil, version = nil },
  },
  search = {
    -- Results per page
    take = 30,
    -- Milliseconds to wait after typing before searching
    debounce = 350,
  },
  details = {
    -- Fetch description, license, dependencies and release notes from the feeds (needs curl),
    -- and the tags to compare two versions from the package's GitHub repository (needs git)
    fetch = true,
  },
  window = {
    -- Fractions of the editor size, or absolute columns / lines when > 1
    width = 0.9,
    height = 0.85,
    -- Fraction of the width given to the details pane
    details_width = 0.4,
    border = "rounded",
  },
  icons = {
    update = "↑",
    vulnerable = "\u{f071}",
    deprecated = "\u{f05e}",
    inconsistent = "≠",
    central = "\u{f015}",
    installed = "✓",
    marked = "●",
    unmarked = "○",
    transitive = "↳",
  },
})
```

### Highlights

Every group links to a standard one by default, so the window and the versions shown in project
files follow your colour scheme:

| Group | Default link | |
|---|---|---|
| `NugetTitle` | `Title` | package name in the details |
| `NugetSection` | `Special` | section headings |
| `NugetId` | `Identifier` | package ids |
| `NugetVersion` | `Number` | versions |
| `NugetLatest` / `NugetInstalled` | `DiagnosticOk` | latest version, installed mark |
| `NugetUpdate` | `DiagnosticWarn` | newer version available |
| `NugetBumpMajor` / `Minor` / `Patch` | `DiagnosticWarn` / `Normal` / `Comment` | kind of update |
| `NugetSeverityLow` / `Moderate` / `High` | `DiagnosticHint` / `DiagnosticWarn` / `DiagnosticError` | advisories (Critical uses High) |
| `NugetDeprecated` | `DiagnosticWarn` | deprecations |
| `NugetInconsistent` | `DiagnosticInfo` | versions differ across projects |
| `NugetMarked` | `DiagnosticOk` | marked for update |
| `NugetSource` | `Constant` | packages from feeds other than nuget.org |
| `NugetUrl` | `Underlined` | links |
| `NugetTab` / `NugetTabActive` | `Comment` / `Title` | tabs |
| `NugetLabel` / `NugetMuted` | `Comment` | labels, secondary text |
| `NugetBusy` | `DiagnosticInfo` | progress in the header |
| `NugetCursorLine` | `CursorLine` | selected row |

## Limitations

- **Private feeds in search.** Feeds that do not implement NuGet's search service (some GitHub
  Packages setups, for instance) cannot be searched; they are reported once and the other feeds
  still answer. Installing and updating from them works, since that goes through `dotnet add`.
- **Feeds that cannot be asked directly** — those that need a credential provider (Azure Artifacts)
  or an encrypted password, and folders. Their packages show only what the search returns, their
  newer versions appear when `dotnet list package --outdated` finishes, which on a large solution
  takes a couple of minutes, and in project files they show nothing; `:Nuget update` and
  `:Nuget version` still work there, through `dotnet`.
- **Release notes** are the link the package gives, or its GitHub releases page, or its notes on
  nuget.org. A package with none of these shows nothing.
- **Comparing versions** needs `git`, a public GitHub repository (the package's repository or
  project site), and tags there called after the version (`1.2.3`, `v1.2.3`, `release-1.2.3`) or
  the package and the version (`Azure.Core_1.2.3`). In a repository that numbers its releases apart
  from its packages, a tag may be another release's.
- **`packages.config` projects** are not supported, as `dotnet list package` does not read them.
- **Where a version is written** is read from the files, not from an MSBuild evaluation:
  conditions on item groups are not decided, and imports other than the `Directory.Build.props`
  chain and `Directory.Build.targets` are not followed. When the version comes from somewhere
  else, changes fall back to `dotnet add`.

## Development

```sh
git clone --depth 1 https://github.com/nvim-lua/plenary.nvim deps/plenary.nvim
nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/ {minimal_init = 'tests/minimal_init.lua'}"
```

See [CONTRIBUTING.md](CONTRIBUTING.md).

## See also

Two more plugins for .NET in Neovim, by the same author:

- [dotnet-tree.nvim](https://github.com/alessandropietrobelli/dotnet-tree.nvim) — a .NET solution explorer, as a neo-tree source: solution folders, projects, references and packages the way the solution declares them. Its `a` key opens this window, on the project or package under the cursor
- [dotnet-counters.nvim](https://github.com/alessandropietrobelli/dotnet-counters.nvim) — live .NET runtime metrics (CPU, memory, GC, exceptions, HTTP latency) in a side panel next to the debugger

## Trademarks

nuget.nvim is an independent project. It is not affiliated with, endorsed or sponsored by Microsoft
or the .NET Foundation, and it is not an official NuGet client. NuGet and .NET are trademarks of
their respective owners, used here only to say what the plugin works with. Package data comes from
the feeds you configure and from nuget.org's public APIs; the tags used to compare two versions are
read from the package's GitHub repository.

## License

[Apache 2.0](LICENSE)
