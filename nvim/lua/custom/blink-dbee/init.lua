-- blink.cmp source for nvim-dbee
-- Serve completions from a disk snapshot; only explicit refreshes query the database.

local Kind = require('blink.cmp.types').CompletionItemKind

--- @class blink.cmp.DbeeSource : blink.cmp.Source
local dbee_source = {}

local TABLES_FILE = vim.fn.stdpath 'state' .. '/dbee/tables.json'
local cache = {}
local prefetch_timer = nil
-- Forward declaration: builds the completion cache from the on-disk snapshot
-- (columns.json). Assigned near the bottom once the file paths are defined.
-- This is intentionally the ONLY data path used while editing, because the
-- live dbee API (vim.fn.DbeeConnectionGet*) is a synchronous RPC to the Go
-- backend that blocks Neovim's main loop -- it cannot be made async from Lua.
local ensure_disk_cache
-- Synchronous variant of the disk loader, used by explicit (user-initiated)
-- actions such as table preview where a return value is needed immediately.
local build_disk_cache_now

function dbee_source.new() return setmetatable({}, { __index = dbee_source }) end

function dbee_source:enabled() return vim.bo.filetype == 'sql' end

local function get_conn()
  local ok = pcall(require, 'dbee')
  if not ok then return nil end
  local api = require 'dbee.api.core'
  local conn_ok, conn = pcall(api.get_current_connection)
  if not conn_ok or not conn then return nil end
  return conn, api
end

local function conn_cache(conn_id)
  cache[conn_id] = cache[conn_id]
    or {
      table_lookup = {},
      disk_loaded = false,
      disk_loading = false,
    }
  return cache[conn_id]
end

local function schedule_prefetch(bufnr, delay_ms)
  if prefetch_timer then
    prefetch_timer:stop()
    prefetch_timer:close()
    prefetch_timer = nil
  end

  prefetch_timer = vim.uv.new_timer()
  if not prefetch_timer then return end

  prefetch_timer:start(delay_ms, 0, function()
    if prefetch_timer then
      prefetch_timer:stop()
      prefetch_timer:close()
      prefetch_timer = nil
    end
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == 'sql' then
        local conn = get_conn()
        if conn then ensure_disk_cache(conn.id) end
      end
    end)
  end)
end

function dbee_source:get_trigger_characters() return { '.' } end

local function child_of_type(node, kind)
  if node then
    for child in node:iter_children() do
      if child:type() == kind then return child end
    end
  end
end

local function catalog_columns(c, name, schema)
  local owners = (c.columns_by_table or {})[name]
  if not owners then return {} end
  if schema then return owners[schema] or {} end
  local first = next(owners)
  if next(owners, first) then return {} end -- ambiguous unqualified name
  return owners[first]
end

-- Only visit FROM/JOIN sources in this query block, not relations in subqueries.
local function each_relation(from, visit)
  if not from then return end
  for child in from:iter_children() do
    if child:type() == 'relation' then visit(child) end
    if child:type() == 'join' then each_relation(child, visit) end
  end
end

-- Parse with a column in place: an unfinished `select o. from ...` otherwise
-- makes the SQL parser consume FROM as the column name and lose the alias.
local function qualified_columns(ctx, c)
  local row, col = ctx.cursor[1], ctx.cursor[2]
  local prefix = ctx.line:sub(1, col)
  local dot = prefix:match('()%.([%w_$#"]*)$')
  if not dot then return c.structure_items or {} end
  local lines = vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false)
  if lines[row] ~= ctx.line then return {} end
  lines[row] = prefix:sub(1, dot) .. 'column_name' .. ctx.line:sub(col + 1):gsub('^[%w_$#"]*', '')
  if lines[row]:match('^%s*[%w_$#".]+%s*$') and #lines == 1 then
    lines[row] = 'select ' .. lines[row]
    dot = dot + 7
  end
  local sql = table.concat(lines, '\n')
  local parser = vim.treesitter.get_string_parser(sql, 'sql', { error = false })
  if not parser then return {} end
  local tree = parser:parse()[1]
  local node = tree:root():named_descendant_for_range(row - 1, dot, row - 1, dot + 1)
  local field = node:parent()
  if not field then return {} end
  local function identifier(n)
    if n then return vim.treesitter.get_node_text(n, sql):gsub('^"(.*)"$', '%1'):lower() end
  end
  if field:type() == 'object_reference' and field:parent():type() == 'relation' then
    local schema = identifier(field:field('schema')[1])
    return vim.tbl_filter(function(item)
      return (item.kind == Kind.Struct or item.kind == Kind.Interface) and item.labelDetails.description == schema
    end, c.structure_items or {})
  end
  if field:type() ~= 'field' then return {} end
  local ref = field:named_child(0)
  if ref:type() ~= 'object_reference' then return {} end
  local name = identifier(ref:field('name')[1])
  local schema = identifier(ref:field('schema')[1])
  if not name then return {} end

  if schema then return catalog_columns(c, name, schema) end

  local function relation_name(relation)
    local object = relation:named_child(0)
    local tbl = object and identifier(object:field('name')[1])
    return identifier(relation:field('alias')[1]) or tbl
  end

  local cte_columns
  local function columns_for(tbl, owner, scope)
    if not tbl then return {} end
    while scope and not owner do
      if scope:type() == 'statement' or scope:type() == 'subquery' then
        for child in scope:iter_children() do
          if child:type() == 'cte' and identifier(child:named_child(0)) == tbl then return cte_columns(child) end
        end
      end
      scope = scope:parent()
    end
    return catalog_columns(c, tbl, owner)
  end

  local function source_columns(relation)
    local object = child_of_type(relation, 'object_reference')
    if not object then return {} end
    return columns_for(identifier(object:field('name')[1]), identifier(object:field('schema')[1]), relation)
  end

  -- Memoize within this parse, including a placeholder for recursive wildcards.
  local projections = {}
  cte_columns = function(cte)
    local key = cte:id()
    if projections[key] then return projections[key] end
    local items = {}
    projections[key] = items
    local function add(column)
      local text = vim.treesitter.get_node_text(column, sql)
      local label = text:sub(1, 1) == '"' and text or text:lower()
      items[#items + 1] = { label = label, kind = Kind.Field, insertText = label, detail = 'CTE column' }
    end
    local arguments = cte:field('argument')
    if #arguments > 0 then
      for _, column in ipairs(arguments) do add(column) end
      return items
    end

    local body = child_of_type(cte, 'statement')
    body = child_of_type(body, 'set_operation') or body -- UNION output names come from its first SELECT
    local projection = child_of_type(child_of_type(body, 'select'), 'select_expression')
    if not projection then return items end
    for term in projection:iter_children() do
      local column = term:field('alias')[1]
      local value = term:field('value')[1]
      if not column and value and value:type() == 'field' then column = value:field('name')[1] end
      if column then
        add(column)
      elseif value and value:type() == 'all_fields' then
        local qualifier = child_of_type(value, 'object_reference')
        local target = qualifier and identifier(qualifier:field('name')[1])
        each_relation(child_of_type(body, 'from'), function(relation)
          if not target or target == relation_name(relation) then
            local columns = source_columns(relation)
            if columns ~= items then vim.list_extend(items, columns) end
          end
        end)
      end
    end
    return items
  end

  local scope = node
  while scope do
    local match
    each_relation(child_of_type(scope, 'from'), function(relation)
      if relation_name(relation) == name then match = relation end
    end)
    if match then return source_columns(match) end
    scope = scope:parent()
  end
  return columns_for(name, nil, node)
end

function dbee_source:get_completions(ctx, callback)
  local conn = get_conn()
  if not conn then
    callback { is_incomplete_forward = false, is_incomplete_backward = false, items = qualified_columns(ctx, {}) }
    return
  end

  local c = conn_cache(conn.id)

  local function complete()
    local items = vim.api.nvim_buf_is_valid(ctx.bufnr) and qualified_columns(ctx, c) or {}
    callback { is_incomplete_forward = false, is_incomplete_backward = false, items = items }
  end
  if c.disk_loaded then return complete() end
  ensure_disk_cache(conn.id)
  vim.schedule(complete)
end

function dbee_source.setup()
  local group = vim.api.nvim_create_augroup('custom-dbee-prefetch', { clear = true })
  vim.api.nvim_create_autocmd({ 'FileType' }, {
    group = group,
    pattern = 'sql',
    callback = function(ev)
      schedule_prefetch(ev.buf, 250)
    end,
  })
  vim.api.nvim_create_autocmd({ 'InsertLeave', 'BufEnter' }, {
    group = group,
    callback = function(ev)
      if vim.bo[ev.buf].filetype == 'sql' then
        schedule_prefetch(ev.buf, 120)
      end
    end,
  })
end

dbee_source.setup()

-- Public helper to clear the table cache and in-memory state.
-- Does NOT clear the persisted columns file (<leader>L handles that).
function dbee_source.clear_cache()
  cache = {}
  os.remove(TABLES_FILE)
end

local function load_structure(conn, api)
  local ok, structures = pcall(api.connection_get_structure, conn.id)
  if not ok or not structures then return nil end
  local c = conn_cache(conn.id)
  local items, objects = {}, {}
  for _, schema in ipairs(structures) do
    local owner = schema.name:lower()
    items[#items + 1] = { label = owner, kind = Kind.Module, insertText = owner, detail = 'schema' }
    local by_name = {}
    for _, obj in ipairs(schema.children or {}) do
      -- Oracle can list the backing table of a materialized view under the same name.
      if not by_name[obj.name] or (obj.type or ''):find 'view' then
        by_name[obj.name] = { name = obj.name, schema = schema.name, type = obj.type or 'table' }
      end
    end
    for _, meta in pairs(by_name) do
      local name = meta.name:lower()
      objects[#objects + 1] = meta
      c.table_lookup[name] = meta
      items[#items + 1] = {
        label = name, insertText = name, kind = meta.type:find 'view' and Kind.Interface or Kind.Struct,
        detail = meta.type .. ' (' .. owner .. ')', labelDetails = { description = owner },
      }
    end
  end
  for _, item in ipairs(c.structure_items or {}) do
    if item.kind == Kind.Field then items[#items + 1] = item end
  end
  c.structure_items = items
  c.live_structure_loaded = true
  return objects
end

function dbee_source.get_schema_for_table(table_name)
  local conn, api = get_conn()
  if not conn then return nil end
  local c = conn_cache(conn.id)
  if vim.tbl_isempty(c.table_lookup) then build_disk_cache_now(conn.id) end
  local key = table_name:lower()
  if not c.table_lookup[key] and not c.live_structure_loaded then load_structure(conn, api) end
  local meta = c.table_lookup[key]
  return meta and meta.schema or nil
end

--- Load the persisted table list from disk.
local function load_tables_file()
  local f = io.open(TABLES_FILE, 'r')
  if not f then return nil end
  local raw = f:read '*a'
  f:close()
  if not raw or raw == '' then return nil end
  local ok, data = pcall(vim.fn.json_decode, raw)
  if ok and type(data) == 'table' then return data end
  return nil
end

--- Save the table list to disk.
local function save_tables_file(tables)
  local dir = vim.fn.fnamemodify(TABLES_FILE, ':h')
  vim.fn.mkdir(dir, 'p')
  local f = io.open(TABLES_FILE, 'w')
  if not f then return end
  f:write(vim.fn.json_encode(tables))
  f:close()
end

-- Fetch the table list from the DB and save to disk.
function dbee_source.fetch_tables()
  local conn, api = get_conn()
  if not conn then return {} end
  local results = load_structure(conn, api)
  if not results then return {} end
  table.sort(results, function(a, b)
    if a.schema == b.schema then return a.name < b.name end
    return a.schema < b.schema
  end)
  save_tables_file(results)
  return results
end

-- Refresh legacy name-only snapshots to get the object types.
-- If `force` is true, always re-fetches from the DB.
-- Otherwise, uses the persisted file if it exists.
function dbee_source.list_tables(force)
  if not force then
    local from_file = load_tables_file()
    if from_file and type(from_file[1]) == 'table' and from_file[1].type then return from_file end
    if from_file and type(from_file[1]) == 'string' then
      local fresh = dbee_source.fetch_tables()
      if #fresh > 0 then return fresh end
      local legacy = {}
      for _, qualified in ipairs(from_file) do
        local schema, name = qualified:match '^(.-)%.(.+)$'
        if schema then legacy[#legacy + 1] = { schema = schema, name = name } end
      end
      return legacy
    end
  end

  return dbee_source.fetch_tables()
end

-- Persistence path for the column index (survives reloads).
local COLUMNS_FILE = vim.fn.stdpath 'state' .. '/dbee/columns.json'

--- Load the persisted column index from disk.
--- @return { column: string, schema: string, table: string, type: string|nil }[]|nil
local function load_columns_file()
  local f = io.open(COLUMNS_FILE, 'r')
  if not f then return nil end
  local raw = f:read '*a'
  f:close()
  if not raw or raw == '' then return nil end
  local ok, data = pcall(vim.fn.json_decode, raw)
  if ok and type(data) == 'table' then return data end
  return nil
end

--- Save the column index to disk.
--- @param entries { column: string, schema: string, table: string, type: string }[]
local function save_columns_file(entries)
  local dir = vim.fn.fnamemodify(COLUMNS_FILE, ':h')
  vim.fn.mkdir(dir, 'p')
  local f = io.open(COLUMNS_FILE, 'w')
  if not f then return end
  f:write(vim.fn.json_encode(entries))
  f:close()
end

-- Build a flat index of every column across all tables by querying the DB.
-- Saves the result to disk for persistence.
-- Returns a list of entries: { column = string, schema = string, table = string }
function dbee_source.fetch_all_columns()
  local conn, api = get_conn()
  if not conn then return {} end

  local objects = dbee_source.fetch_tables()
  if #objects == 0 then return {} end

  local entries = {}
  for _, meta in ipairs(objects) do
    local ok, columns = pcall(api.connection_get_columns, conn.id, {
      table = meta.name,
      schema = meta.schema,
      materialization = meta.type,
    })
    if ok and columns then
      for _, col in ipairs(columns) do
        entries[#entries + 1] = { column = col.name, schema = meta.schema, table = meta.name, type = meta.type }
      end
    end
  end

  table.sort(entries, function(a, b)
    if a.column:lower() == b.column:lower() then return a.table:lower() < b.table:lower() end
    return a.column:lower() < b.column:lower()
  end)

  save_columns_file(entries)
  conn_cache(conn.id).disk_loaded = false
  return entries
end

-- Return the column index. If `force` is true, always re-fetch from the DB.
-- Otherwise, try the persisted file first, then fetch.
function dbee_source.list_all_columns(force)
  if not force then
    -- try persisted file
    local from_file = load_columns_file()
    if from_file and from_file[1] then
      if from_file[1].type then return from_file end
      vim.notify 'Updating the column cache to include table and view types...'
      local fresh = dbee_source.fetch_all_columns()
      return #fresh > 0 and fresh or from_file
    end
  end

  return dbee_source.fetch_all_columns()
end

-- Build the in-memory completion cache from the on-disk snapshot (columns.json,
-- with tables.json as a supplement). Pure file IO + Lua, NO database RPC, so it
-- never blocks on the network. `c` is the per-connection cache table.
local function populate_from_disk(c)
  local column_entries = load_columns_file() or {}
  local table_entries = load_tables_file() or {}

  local schemas = {}
  local tables = {}
  local items = {}

  for _, entry in ipairs(table_entries) do
    local schema, tbl, object_type
    if type(entry) == 'string' then
      schema, tbl = entry:match '^(.-)%.(.+)$'
    else
      schema, tbl, object_type = entry.schema, entry.name, entry.type
    end
    if schema and tbl then
      schemas[schema:lower()] = schema
      local key = tbl:lower()
      local qualified = schema:lower() .. '.' .. key
      if not tables[qualified] then
        tables[qualified] = true
        object_type = object_type or 'table'
        c.table_lookup[key] = { name = tbl, schema = schema, type = object_type }
        items[#items + 1] = {
          label = tbl:lower(),
          kind = object_type:find 'view' and Kind.Interface or Kind.Struct,
          insertText = tbl:lower(),
          detail = object_type .. ' (' .. schema:lower() .. ')',
          labelDetails = { description = schema:lower() },
        }
      end
    end
  end

  local columns_by_table = {}
  -- Columns (and any tables/schemas only present in columns.json).
  for _, e in ipairs(column_entries) do
    if e.schema then schemas[e.schema:lower()] = e.schema end
    local qualified = e.table and (e.schema or ''):lower() .. '.' .. e.table:lower()
    if qualified and not tables[qualified] then
      local key = e.table:lower()
      tables[qualified] = true
      local object_type = e.type or 'table'
      c.table_lookup[key] = { name = e.table, schema = e.schema, type = object_type }
      items[#items + 1] = {
        label = e.table:lower(),
        kind = object_type:find 'view' and Kind.Interface or Kind.Struct,
        insertText = e.table:lower(),
        detail = object_type .. ' (' .. (e.schema or ''):lower() .. ')',
        labelDetails = { description = (e.schema or ''):lower() },
      }
    end
    if e.column then
      items[#items + 1] = {
        label = e.column:lower(),
        kind = Kind.Field,
        insertText = e.column:lower(),
        detail = 'column (' .. (e.table or ''):lower() .. ')',
        labelDetails = { description = (e.table or ''):lower() },
      }
      if e.table and e.schema then
        local tbl, owner = e.table:lower(), e.schema:lower()
        columns_by_table[tbl] = columns_by_table[tbl] or {}
        local owners = columns_by_table[tbl]
        owners[owner] = owners[owner] or {}
        table.insert(owners[owner], items[#items])
      end
    end
  end

  -- Schema items.
  for _, schema in pairs(schemas) do
    items[#items + 1] = { label = schema:lower(), kind = Kind.Module, insertText = schema:lower(), detail = 'schema' }
  end

  c.structure_items = items
  c.columns_by_table = columns_by_table
  c.disk_loaded = true
end

-- Async (non-blocking) disk load: kicks off a scheduled build once per
-- connection. Returns immediately; completion picks up items on the next query.
ensure_disk_cache = function(conn_id)
  local c = conn_cache(conn_id)
  if c.disk_loaded or c.disk_loading then return end
  c.disk_loading = true
  vim.schedule(function()
    local ok = pcall(populate_from_disk, c)
    c.disk_loading = false
    if not ok then c.disk_loaded = false end
  end)
end

-- Synchronous disk load for explicit, user-initiated commands.
build_disk_cache_now = function(conn_id)
  local c = conn_cache(conn_id)
  if c.disk_loaded then return end
  pcall(populate_from_disk, c)
end

return dbee_source
