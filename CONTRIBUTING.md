# Contributing

Thanks for taking a look. Issues and pull requests are both welcome.

## Reporting a bug

Please include:

- Neovim version (`nvim --version`)
- The output of `:checkhealth nuget`
- Whether the solution is `.sln` or `.slnx`, and whether it uses central package management
  (`Directory.Packages.props`)
- Which feeds are configured (`dotnet nuget list source`), with private URLs redacted
- For wrong data, the output of the command behind it, run in the solution's directory. Sanitise
  project paths and feed URLs, but keep the structure — the parsers read the JSON exactly as the SDK
  writes it:

  ```sh
  dotnet list <solution> package --include-transitive --format json   # the package list
  dotnet list <solution> package --outdated --format json             # newer versions
  dotnet package search <id> --exact-match --format json              # versions of one package
  ```

- For a failed install or update, the message in the notification and the result of running the
  same `dotnet add <project> package <id> --version <version>` in a terminal

The most common reports, and what they usually are:

- *"A private feed shows an error when I search"*: the feed does not offer NuGet's search service,
  or its credentials are not available to `dotnet`. Run `dotnet package search <id>` in a terminal:
  if it fails there too, it is not the plugin.
- *"An update I know about is missing"*: if the package lives on a feed that is not
  asked directly (`:checkhealth nuget` says which), it shows up when `dotnet list package --outdated`
  finishes — the header says *verifying versions with dotnet* until then.
- *"It is slow to open"*: the package list itself is `dotnet list package`, and on a solution with
  hundreds of projects that takes a while. The window fills in as soon as it returns.

## Development setup

Point your plugin manager at a local checkout instead of the GitHub repo. With lazy.nvim:

```lua
{ "alessandropietrobelli/nuget.nvim", dir = "~/src/nuget.nvim", cmd = "Nuget", opts = {} }
```

Restart Neovim (or `:Lazy reload nuget.nvim`) to pick up changes. A throwaway solution makes the
write paths safe to try:

```sh
dotnet new sln -n Lab && dotnet new classlib -n Api -f net8.0 && dotnet sln add Api
dotnet add Api package Newtonsoft.Json -v 12.0.1   # vulnerable
dotnet add Api package Serilog -v 2.10.0           # outdated
```

## Before opening a pull request

```sh
stylua lua/ plugin/ tests/   # formatting is enforced in CI
luacheck lua/ plugin/ tests/
nvim --headless -u tests/minimal_init.lua \
  -c "PlenaryBustedDirectory tests/ {minimal_init = 'tests/minimal_init.lua'}"
```

The suite needs [plenary.nvim](https://github.com/nvim-lua/plenary.nvim): clone it into `deps/`, or it
is picked up from lazy.nvim's install directory. It needs no internet connection: the window tests
run against a fake `dotnet` that replays the fixtures, and the feed tests run `curl` against a server
on localhost. CI also loads every module and runs the suite on Neovim 0.10, stable and nightly.

Keep `README.md` in sync when you change behaviour, keys or configuration defaults — its `setup()`
block mirrors `default_config` in `lua/nuget/init.lua`.

`doc/nuget.txt`, the `:help` file, is generated from `README.md` with
[panvimdoc](https://github.com/kdheepak/panvimdoc): when you change the README, regenerate it and
commit both together. With [pandoc](https://pandoc.org) installed, from a panvimdoc checkout:

```sh
./panvimdoc.sh --project-name nuget --input-file /path/to/README.md \
  --vim-version "Neovim >= 0.10" --description "NuGet package manager: browse, update, consolidate and audit a .NET solution" \
  --toc true --treesitter true --ignore-rawblocks true --shift-heading-level-by -1
```

Parts of the README that make no sense in `:help` (the demo) sit between
`<!-- panvimdoc-ignore-start -->` and `<!-- panvimdoc-ignore-end -->`.

Since 0.3.0 `doc/nuget.txt` has also been edited by hand, mirroring each README change, so it can
differ in wrapping from what panvimdoc would produce. Either way works: edit both files in the
same commit, or regenerate it and check the diff.

## Commit messages

Pull requests are squash-merged, so the pull request title becomes the commit
title on `main`. Write it the way the history already reads:

- An imperative sentence, capitalised, with no trailing period:
  *Add…*, *Fix…*, *Read…*, *Say…*.
- Say what changes for someone using the plugin, not which file you touched:
  *Open on a package, and tell other plugins when packages changed* rather
  than *Update ui/init.lua*.
- End with the issue it closes and then the pull request, in parentheses:
  `(#41) (#42)`. A pull request with no issue gets just its own number.
- A release is its own commit, titled `Release X.Y.Z` and nothing else.

The body, when there is one, explains why the change is needed; what changed is
in the diff. Close the issue in the last line, as `Closes #41`.

## Code layout

| Path | Responsibility |
|---|---|
| `lua/nuget/init.lua` | `setup`, configuration, `open` |
| `lua/nuget/solution.lua` | finding the solution or projects; where each project's version is written |
| `lua/nuget/cli.lua` | `dotnet list package`, `package search`, `add` / `remove package`, `restore` |
| `lua/nuget/plan.lua` | turns "this version in these projects" into steps, one per place the version is written |
| `lua/nuget/xml.lua` | edits package items in MSBuild files as text, for what `dotnet add` refuses to touch |
| `lua/nuget/model.lua` | merges the reports into one view per package: versions, latest, advisories, deprecation |
| `lua/nuget/feeds.lua` | which feed each package comes from, `nuget.config` and its credentials, requests to a feed |
| `lua/nuget/fast.lua` | the quick checks: latest versions, vulnerability database, bounded concurrency |
| `lua/nuget/registry.lua` | the feed's metadata for the details pane (and deprecations) |
| `lua/nuget/changes.lua` | links to what an update changes: release notes from the nuspec, comparison from the tags on GitHub |
| `lua/nuget/semver.lua` | NuGet version ordering and version ranges |
| `lua/nuget/ui/init.lua` | the window: state, loading, keys, actions |
| `lua/nuget/ui/view.lua` | list and details content — pure, no window access |
| `lua/nuget/ui/layout.lua` | the floating windows and highlight groups |
| `lua/nuget/ui/checklist.lua` | the project picker |
| `lua/nuget/health.lua` | `:checkhealth nuget` |
| `plugin/nuget.lua` | the `:Nuget` command |

### Fixtures

`tests/fixtures/` holds real SDK output for a small solution with a vulnerable, an outdated and a
deprecated package, with paths and feed names replaced. When a fix depends on what the SDK prints,
add a capture rather than hand-written JSON.

## Scope

This is a *package manager*: finding, installing, updating, consolidating and removing NuGet
packages, and showing what is wrong with the ones installed. Things that do not belong here:
building and running projects, solution exploration (see
[dotnet-tree.nvim](https://github.com/alessandropietrobelli/dotnet-tree.nvim)), editing
`nuget.config` or feed credentials.

## License

By contributing you agree that your contributions are licensed under the [Apache-2.0](LICENSE)
license that covers this project.
