local runner = require 'custom.dadbod-runner'
local M = {}
local catalogs, samples = {}, {}
local indexes = {}

-- ALL_OBJECTS also lists the backing table of a materialized view. Keep the
-- view label and restrict both pickers to the same set of application owners.
local objects = [[SELECT o.owner, o.object_name, MIN(o.object_type) AS kind
  FROM all_objects o JOIN all_users u ON u.username = o.owner
  WHERE u.common = 'NO' AND o.object_type IN ('TABLE','VIEW','MATERIALIZED VIEW')
  GROUP BY o.owner, o.object_name]]
local queries = {
  tables = [[SELECT JSON_ARRAY(t.owner,t.object_name,t.kind) FROM (]] .. objects .. [[) t ORDER BY t.owner,t.object_name]],
  columns = [[SELECT JSON_ARRAY(t.owner,t.object_name,t.kind,c.column_name) FROM (]] .. objects .. [[) t
    JOIN all_tab_columns c ON c.owner=t.owner AND c.table_name=t.object_name ORDER BY c.column_name,t.owner,t.object_name]],
}

local function catalog(kind, force, callback)
  local url = runner.connection()
  local key = vim.fn.sha256(url) .. '-' .. kind
  local dir = vim.fn.stdpath 'state' .. '/dadbod/catalog'
  local path = dir .. '/' .. key .. '.json'
  local source = vim.api.nvim_get_current_buf()
  local function deliver(rows)
    if vim.api.nvim_buf_is_valid(source) and vim.api.nvim_get_current_buf() == source then callback(rows, url, source) end
  end
  local entry = catalogs[key] or {}
  catalogs[key] = entry
  if entry.waiting then table.insert(entry.waiting, deliver); return end
  if not force then
    if not entry.rows and vim.fn.filereadable(path) == 1 then
      local ok, rows = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(path), '\n')) end)
      if ok and type(rows) == 'table' then entry.rows = rows end
    end
    if entry.rows then return deliver(entry.rows) end
  end
  entry.waiting = { deliver }
  runner.query(url, 'set heading off\nset pagesize 0\nset linesize 32767\n' .. queries[kind] .. ';', function(out)
    if catalogs[key] ~= entry then return end
    local waiting = entry.waiting
    entry.waiting = nil
    if out.code ~= 0 then return vim.notify(vim.trim((out.stderr or '') .. (out.stdout or '')), vim.log.levels.ERROR) end
    local rows = {}
    for line in (out.stdout or ''):gmatch('[^\r\n]+') do
      if line:find('%S') then
        local ok, row = pcall(vim.json.decode, vim.trim(line))
        if not ok or type(row) ~= 'table' or not row[3] then return vim.notify('Unexpected Oracle catalog output', vim.log.levels.ERROR) end
        rows[#rows + 1] = row
      end
    end
    entry.rows = rows
    indexes[url] = nil
    vim.fn.mkdir(dir, 'p', 448)
    local fd, tmp = vim.uv.fs_mkstemp(path .. '.XXXXXX')
    if fd then
      vim.uv.fs_close(fd)
      local ok, status = pcall(vim.fn.writefile, { vim.json.encode(rows) }, tmp)
      if not ok or status ~= 0 or not vim.uv.fs_rename(tmp, path) then vim.uv.fs_unlink(tmp) end
    end
    for _, fn in ipairs(waiting) do fn(rows) end
  end)
end

local function quote(name) return '"' .. name:gsub('"', '""') .. '"' end
local function label(row) return ('%s.%s [%s]'):format(row[1], row[2], row[3]) end

-- SQL*Plus emits real CSV. Count fields in the raw bytes under the cursor;
-- quoted commas, escaped quotes and embedded newlines stay in their field.
local function current_column()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row, byte = cursor[1], cursor[2]
  local lines = vim.api.nvim_buf_get_lines(0, 0, row, false)
  local header, field, quoted, selected = {}, 1, false, nil
  local value = ''
  for lnum, line in ipairs(lines) do
    local pos = 1
    while pos <= #line do
      if lnum == row and pos > byte and not selected then selected = field end
      local ch = line:sub(pos, pos)
      if ch == '"' then
        if quoted and line:sub(pos + 1, pos + 1) == '"' then
          if lnum == 1 then value = value .. '"' end
          pos = pos + 1
        else quoted = not quoted end
      elseif ch == ',' and not quoted then
        if lnum == 1 then header[field] = value end
        field, value = field + 1, ''
      elseif lnum == 1 then value = value .. ch end
      pos = pos + 1
    end
    if lnum == 1 then header[field] = value end
    if lnum == row then return header[selected or field] end
    if not quoted then field, value = 1, '' end
  end
end

local function preview(row, url, source, where)
  local object = quote(row[1]) .. '.' .. quote(row[2])
  local key = url .. '\n' .. object
  local result = { url = url, source = source, offset = 0, size = 50, base = 'SELECT * FROM ' .. object }
  result.filter = function()
    local col = current_column()
    if not col or col == '' then return vim.notify('Place the cursor on a column') end
    vim.ui.input({ prompt = 'Filter ' .. col .. ' LIKE: ' }, function(value)
      if value and value ~= '' then preview(row, url, source, quote(col) .. " LIKE '" .. value:gsub("'", "''") .. "'") end
    end)
  end
  if where then
    result.base = result.base .. ' WHERE ' .. where
  elseif samples[key] then
    result.lines = samples[key]
    return runner.show(result)
  else
    result.remember = function(page) if page.offset == 0 then samples[key] = page.lines end end
  end
  runner.sample(result)
end

local function pick(rows, url, source, edit)
  local choices = edit and vim.list_extend({ 'Edit column filters' }, rows) or rows
  vim.ui.select(choices, { prompt = 'Preview table or view:', format_item = function(row) return type(row) == 'string' and row or label(row) end }, function(row)
    if type(row) == 'string' then return edit() end
    if row then preview(row, url, source) end
  end)
end

function M.tables() catalog('tables', false, pick) end

function M.columns(force)
  catalog('columns', force, function(rows, url, source)
    vim.ui.select(rows, { prompt = 'Find column:', format_item = function(row) return row[4] .. ' → ' .. label(row) end }, function(row)
      if row then preview(row, url, source) end
    end)
  end)
end

function M.matching_tables()
  catalog('columns', false, function(rows, url, source)
    local objects_by_name = {}
    for _, row in ipairs(rows) do
      local key = label(row)
      local obj = objects_by_name[key] or { row = row, columns = {} }
      objects_by_name[key] = obj
      obj.columns[row[4]] = true
    end
    local selected = {}
    local function choose()
      local matches, names = {}, {}
      for _, obj in pairs(objects_by_name) do
        local keep = true
        for col in pairs(selected) do if not obj.columns[col] then keep = false; break end end
        if keep then
          matches[#matches + 1] = obj.row
          for col in pairs(obj.columns) do names[col] = true end
        end
      end
      local choices = vim.tbl_keys(names)
      table.sort(choices)
      local show = {}
      if next(selected) then table.insert(choices, 1, show) end
      vim.ui.select(choices, { prompt = 'Required columns:', format_item = function(col)
        if col == show then return ('Show matching tables (%d)'):format(#matches) end
        return selected[col] and col .. ' [remove]' or col
      end }, function(col)
        if not col then return end
        if col == show then return pick(matches, url, source, choose) end
        selected[col] = not selected[col] or nil
        choose()
      end)
    end
    choose()
  end)
end

function M.under_cursor()
  local name = vim.fn.expand '<cword>'
  if name == '' then return end
  local line = vim.api.nvim_get_current_line()
  local prefix = line:sub(1, vim.api.nvim_win_get_cursor(0)[2] + 1)
  local owner = prefix:match('([%w_$#]+)%."?[%w_$#]*$')
  if not owner then
    local pattern = [[\c\<]] .. vim.fn.escape(name, [[\.*$^~[]]) .. [[\>\s\+as\s*(]]
    if vim.fn.search(pattern, 'nw') > 0 then
      vim.cmd "normal! m'"
      vim.fn.search(pattern, 'w')
      return
    end
  end
  catalog('tables', false, function(rows, url, source)
    local matches = vim.tbl_filter(function(row) return row[2]:lower() == name:lower() and (not owner or row[1]:lower() == owner:lower()) end, rows)
    if #matches == 1 then return preview(matches[1], url, source) end
    if #matches > 1 then return pick(matches, url, source) end
    vim.notify('No table or view found: ' .. name .. '. Use <leader>R to refresh.')
  end)
end

function M.clear()
  local key = vim.fn.sha256(runner.connection()) .. '-tables'
  catalogs[key], indexes[runner.connection()], samples = nil, nil, {}
  vim.fn.delete(vim.fn.stdpath 'state' .. '/dadbod/catalog/' .. key .. '.json')
  vim.cmd.DBCompletionClearCache()
end

local function completion_index(rows)
  local index = { tables = {}, owners = {}, columns = {} }
  for _, row in ipairs(rows) do
    local owner, tbl, col = row[1]:lower(), row[2]:lower(), row[4]:lower()
    local by_owner = index.columns[tbl] or {}
    index.columns[tbl] = by_owner
    if not by_owner[owner] then
      by_owner[owner] = {}
      index.owners[owner] = index.owners[owner] or {}
      local item = { label = tbl, kind = vim.lsp.protocol.CompletionItemKind.Struct, detail = row[1] .. ' (' .. row[3] .. ')' }
      table.insert(index.owners[owner], item)
      table.insert(index.tables, item)
    end
    table.insert(by_owner[owner], { label = col, kind = vim.lsp.protocol.CompletionItemKind.Field, detail = row[1] .. '.' .. row[2] })
  end
  return index
end

local function child(node, kind)
  if node then for n in node:iter_children() do if n:type() == kind then return n end end end
end

-- Dadbod has no query-block scope or CTE projections. Use the same catalog as
-- the pickers for those and for unqualified tables in standalone SQL files.
local function scoped_items(ctx, index, dot)
  local lines = vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false)
  local row, col = ctx.cursor[1], ctx.cursor[2]
  if lines[row] ~= ctx.line then return end
  lines[row] = ctx.line:sub(1, dot) .. 'column_name' .. ctx.line:sub(col + 1):gsub('^[%w_$#"]*', '')
  if #lines == 1 and lines[1]:match('^%s*[%w_$#".]+%s*$') then lines[1], dot = 'select ' .. lines[1], dot + 7 end
  local sql = table.concat(lines, '\n')
  local ok, parser = pcall(vim.treesitter.get_string_parser, sql, 'sql')
  if not ok or not parser then return end
  local node = parser:parse()[1]:root():named_descendant_for_range(row - 1, dot, row - 1, dot + 1)
  local function identifier(n)
    if n then return vim.treesitter.get_node_text(n, sql):gsub('^"(.*)"$', '%1'):lower() end
  end
  local function field(n, key) return n and identifier(n:field(key)[1]) end
  local ref = node and node:parent()
  if not ref then return end
  if ref:type() == 'object_reference' and ref:parent():type() == 'relation' then return index.owners[field(ref, 'schema')] end
  if ref:type() ~= 'field' then return end
  ref = ref:named_child(0)
  if not ref or ref:type() ~= 'object_reference' then return end
  local name, owner = field(ref, 'name'), field(ref, 'schema')
  local function relations(from, visit)
    if not from then return end
    for relation in from:iter_children() do
      if relation:type() == 'relation' then visit(relation) elseif relation:type() == 'join' then relations(relation, visit) end
    end
  end
  local seen = {}
  local projection
  local function resolve(tbl, schema, scope)
    while scope and not schema do
      for cte in scope:iter_children() do
        if cte:type() == 'cte' and identifier(cte:named_child(0)) == tbl then return projection(cte) end
      end
      scope = scope:parent()
    end
    local owners = index.columns[tbl]
    if not owners then return end
    if schema then return owners[schema] end
    local first = next(owners)
    return next(owners, first) == nil and owners[first] or {}
  end
  local function relation_name(n) return field(n, 'alias') or field(child(n, 'object_reference'), 'name') end
  local function relation_columns(n)
    local object = child(n, 'object_reference')
    return resolve(field(object, 'name'), field(object, 'schema'), n)
  end
  projection = function(cte)
    if seen[cte:id()] then return seen[cte:id()] end
    local items = {}
    seen[cte:id()] = items
    local function add(n)
      local text = vim.treesitter.get_node_text(n, sql)
      items[#items + 1] = { label = text:sub(1, 1) == '"' and text or text:lower(), kind = vim.lsp.protocol.CompletionItemKind.Field }
    end
    local args = cte:field('argument')
    if #args > 0 then for _, arg in ipairs(args) do add(arg) end; return items end
    local body = child(cte, 'statement')
    body = child(body, 'set_operation') or body
    local list = child(child(body, 'select'), 'select_expression')
    if not list then return items end
    for term in list:iter_children() do
      local column, value = term:field('alias')[1], term:field('value')[1]
      if not column and value and value:type() == 'field' then column = value:field('name')[1] end
      if column then add(column)
      elseif value and value:type() == 'all_fields' then
        local target = field(child(value, 'object_reference'), 'name')
        relations(child(body, 'from'), function(n)
          if not target or target == relation_name(n) then
            local extra = relation_columns(n)
            if extra and extra ~= items then vim.list_extend(items, extra) end
          end
        end)
      end
    end
    return items
  end
  if owner then return resolve(name, owner) end
  local scope = node
  while scope do
    local match
    relations(child(scope, 'from'), function(n) if relation_name(n) == name then match = n end end)
    if match then return relation_columns(match) end
    scope = scope:parent()
  end
  return resolve(name, nil, node)
end

function M.complete(ctx, items)
  local ok, url = pcall(runner.connection)
  if not ok then return items end
  if not indexes[url] then
    catalog('columns', false, function(rows) if not indexes[url] then indexes[url] = completion_index(rows) end end)
  end
  local index = indexes[url]
  if not index then return items end
  local dot = ctx.line:sub(1, ctx.cursor[2]):match('()%.([%w_$#"]*)$')
  local extra = dot and scoped_items(ctx, index, dot) or nil
  if extra then items = {} elseif not dot then extra = index.tables end
  for _, item in ipairs(extra or {}) do
    items[#items + 1] = vim.tbl_extend('force', item, { source_id = 'dadbod', source_name = 'Dadbod', cursor_column = ctx.cursor[2], score_offset = 0 })
  end
  return items
end

return M
