-- Finds and edits package items in MSBuild files as text, so everything else in the file
-- (formatting, comments, other items) stays exactly as it was.
--
-- Only what the SDK cannot edit goes through here: items in Directory.Build.props and
-- GlobalPackageReference (`dotnet add` refuses "items in imported files"). The versions shown
-- inside project files are read here too.
local M = {}

--- The text with comments blanked out (same length, so positions still match the original).
---@param text string
---@return string
local function without_comments(text)
  return (text:gsub("<!%-%-.-%-%->", function(c)
    return (c:gsub("[^\n]", " "))
  end))
end

--- The `>` that closes a start tag: one inside a quoted value does not count.
---@param text string
---@param from integer position just after the tag name
---@return integer?
local function tag_end(text, from)
  local pos = from
  while true do
    local at = text:find("[>\"']", pos)
    if not at then
      return nil
    end
    local char = text:sub(at, at)
    if char == ">" then
      return at
    end
    local close = text:find(char, at + 1, true)
    if not close then
      return nil
    end
    pos = close + 1
  end
end

--- The child elements of an item that hold only text, by lower-case name.
---@param text string
---@param from integer first position of the item's body
---@param to integer last one
---@return table<string, {value: string, start: integer, stop: integer}>
local function text_children(text, from, to)
  local children = {}
  local pos = from
  while true do
    local s, e, name = text:find("<(%w+)", pos)
    if not s or s > to then
      return children
    end
    local gt = tag_end(text, e + 1)
    if not gt or gt > to then
      return children
    end
    pos = gt + 1
    local value, stop = text:match("^([^<]*)()</" .. name .. "%s*>", pos)
    if value and text:sub(gt - 1, gt - 1) ~= "/" then
      children[name:lower()] = { value = vim.trim(value), start = pos, stop = stop - 1 }
    end
  end
end

--- Attributes of a start tag body, by lower-case name: { name = {value, start, stop} } where
--- start/stop are the positions of the value inside the whole text.
---@param text string
---@param from integer position just after the tag name
---@param to integer position of the closing `>`
local function attributes(text, from, to)
  local attrs = {}
  local pos = from
  while pos < to do
    local s, e, name, quote = text:find("([%w_:%.%-]+)%s*=%s*([\"'])", pos)
    if not s or s >= to then
      break
    end
    local close = text:find(quote, e + 1, true)
    if not close or close > to then
      break
    end
    attrs[name:lower()] = { value = text:sub(e + 1, close - 1), start = e + 1, stop = close - 1 }
    pos = close + 1
  end
  return attrs
end

---@class NugetXmlItem
---@field tag string as written in the file
---@field start integer first character of the element
---@field stop integer last character of the element
---@field attrs table<string, {value: string, start: integer, stop: integer}>
---@field children table<string, {value: string, start: integer, stop: integer}> <Version>…</Version> and the like

--- Whether an Include/Update value names the package (it can be a `;` separated list).
---@param value string?
---@param id string
local function names(value, id)
  if not value then
    return false
  end
  for part in value:gmatch("[^;]+") do
    if vim.trim(part):lower() == id:lower() then
      return true
    end
  end
  return false
end

--- Every `<tag …>` element of the text with one of `tags`, in the order they appear; those in
--- comments are left out.
---@param text string
---@param tags string[] PackageReference | PackageVersion | GlobalPackageReference
---@return NugetXmlItem[]
function M.items(text, tags)
  local clean = without_comments(text)
  local items = {}
  for _, tag in ipairs(tags) do
    local pos = 1
    while true do
      local s = clean:find("<" .. tag .. "[%s/>]", pos)
      if not s then
        break
      end
      local gt = tag_end(clean, s + #tag + 1)
      if not gt then
        break
      end
      local self_closing = clean:sub(gt - 1, gt - 1) == "/"
      local attrs = attributes(clean, s + #tag + 1, gt)
      local stop, children = gt, {}
      if not self_closing then
        local close_s, close_e = clean:find("</" .. tag .. "%s*>", gt)
        if not close_s then
          break
        end
        stop = close_e
        children = text_children(clean, gt + 1, close_s - 1)
      end
      table.insert(items, { tag = tag, start = s, stop = stop, attrs = attrs, children = children })
      pos = stop + 1
    end
  end
  table.sort(items, function(a, b)
    return a.start < b.start
  end)
  return items
end

--- Every `<tag Include="id" …>` (or Update="id") element in the text.
---@param text string
---@param tag string PackageReference | PackageVersion | GlobalPackageReference
---@param id string
---@return NugetXmlItem[]
function M.find(text, tag, id)
  return vim.tbl_filter(function(item)
    local include = item.attrs.include or item.attrs.update
    return include ~= nil and names(include.value, id)
  end, M.items(text, { tag }))
end

--- The values a property is given in the text, in order; those in comments are left out.
---@param text string
---@param name string
---@return {value: string, conditional: boolean}[]
function M.property(text, name)
  local clean = without_comments(text)
  local out, pos = {}, 1
  while true do
    local s, e = clean:find("<" .. name .. "[%s>]", pos)
    local gt = s and tag_end(clean, s + #name + 1)
    if not gt then
      return out
    end
    local value = clean:match("^([^<]*)</" .. name .. "%s*>", gt + 1)
    if value then
      table.insert(out, {
        value = vim.trim(value),
        conditional = attributes(clean, s + #name + 1, gt).condition ~= nil,
      })
    end
    pos = e + 1
  end
end

--- What the `<Import Project="…">` elements of the text name, in order.
---@param text string
---@return string[]
function M.imports(text)
  return vim.tbl_map(function(item)
    return item.attrs.project and item.attrs.project.value or ""
  end, M.items(text, { "Import" }))
end

--- The version an item sets, and where: an attribute, or a child element of that name.
---@param item NugetXmlItem
---@param name string "version" | "versionoverride"
---@return {value: string, start: integer, stop: integer}?
function M.version_of(item, name)
  return item.attrs[name] or item.children[name]
end

--- Replace the version of a package: in every item that sets one, since several mean a condition
--- each (a version per target framework). Fails rather than overwrite an MSBuild property reference.
---@param text string
---@param tag string
---@param id string
---@param name string "version" | "versionoverride"
---@param version string
---@return string? text, string? error
function M.set_version(text, tag, id, name, version)
  local found = {}
  for _, item in ipairs(M.find(text, tag, id)) do
    local v = M.version_of(item, name)
    if v and v.value:find("$(", 1, true) then
      return nil, ("the version of %s is the MSBuild property %s: edit that property by hand"):format(id, v.value)
    end
    table.insert(found, v)
  end
  if #found == 0 then
    return nil, ("no %s for %s with a %s"):format(tag, id, name)
  end
  -- From the last one, so the positions of the others stay right
  for i = #found, 1, -1 do
    text = text:sub(1, found[i].start - 1) .. version .. text:sub(found[i].stop + 1)
  end
  return text
end

--- Add `<PackageReference Include="id" />` to a project: with its other references, when they are in
--- a group that always applies, or in a group of its own at the end.
---@param text string
---@param id string
---@return string? text, string? error
function M.add_reference(text, id)
  if #M.find(text, "PackageReference", id) > 0 then
    return text
  end
  local clean = without_comments(text)
  local eol = text:find("\r\n", 1, true) and "\r\n" or "\n"
  local item = ('<PackageReference Include="%s" />'):format(id)
  -- Inside a <Choose> or a <Target> a group without a condition may still not apply
  if not clean:find("<Choose[%s>]") and not clean:find("<Target[%s>]") then
    for from, body in clean:gmatch("<ItemGroup%s*>()(.-)</ItemGroup%s*>") do
      local last
      for _, other in ipairs(M.items(body, { "PackageReference" })) do
        last = other
      end
      if last then
        local at = from + last.stop - 1
        local before = clean:sub(1, from + last.start - 2):match("\n([ \t]*)$")
        return text:sub(1, at) .. (before and (eol .. before) or "") .. item .. text:sub(at + 1)
      end
    end
  end
  local close = clean:find("</Project%s*>%s*$")
  if not close then
    return nil, "the project has no </Project>"
  end
  local lead = text:sub(1, close - 1):find("\n[ \t]*$") and "" or eol
  local group = table.concat({ "  <ItemGroup>", "    " .. item, "  </ItemGroup>", "" }, eol)
  return text:sub(1, close - 1) .. lead .. group .. text:sub(close)
end

--- Remove the item from the text, together with its line when it is alone on it.
---@param text string
---@param tag string
---@param id string
---@return string? text, string? error
function M.remove(text, tag, id)
  local item = M.find(text, tag, id)[1]
  if not item then
    return nil, ("no %s for %s"):format(tag, id)
  end
  local include = (item.attrs.include or item.attrs.update or {}).value or ""
  if include:find(";", 1, true) then
    return nil, ("%s is listed together with other packages; remove it by hand"):format(id)
  end
  local s, e = item.start, item.stop
  local line_start = s
  while line_start > 1 and text:sub(line_start - 1, line_start - 1):match("[ \t]") do
    line_start = line_start - 1
  end
  local line_end = e
  while text:sub(line_end + 1, line_end + 1):match("[ \t]") do
    line_end = line_end + 1
  end
  local at_line_start = line_start == 1 or text:sub(line_start - 1, line_start - 1) == "\n"
  local after_line = text:match("^\r?\n()", line_end + 1)
  if at_line_start and after_line then
    return text:sub(1, line_start - 1) .. text:sub(after_line)
  end
  return text:sub(1, s - 1) .. text:sub(e + 1)
end

---@param path string
---@return string?
function M.read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

---@param path string
---@param text string
---@return boolean ok, string? error
function M.write(path, text)
  local f, err = io.open(path, "wb")
  if not f then
    return false, err
  end
  f:write(text)
  f:close()
  return true
end

return M
