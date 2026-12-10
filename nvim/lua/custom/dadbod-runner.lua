local M = {}
local active, result_buf, shown
local by_source = {}

function M.connection()
  local default = (vim.g.dbs or {})[vim.g.dadbod_default_connection]
  local url = vim.fn['db#resolve'](vim.w.db or vim.t.db or vim.b.db or vim.g.db or default or '')
  if not url:match '^oracle:' then error('These query shortcuts require an Oracle connection') end
  return url
end

-- Dadbod supplies the same client and login arguments as :DB. Keep the handle
-- so closing a result can stop SQL*Plus, including the rest of a batch.
function M.query(url, script, callback)
  local argv = vim.fn['db#adapter#dispatch'](url, 'filter')
  local input = table.concat({
    'whenever oserror exit failure rollback', 'whenever sqlerror exit failure rollback',
    'set define off', 'set echo off', 'set verify off', 'set feedback off', 'set sqlblanklines on',
    script, 'exit success', '',
  }, '\n')
  local ok, job = pcall(vim.system, argv, { stdin = input, text = true }, vim.schedule_wrap(callback))
  if ok then return job end
  vim.schedule(function() callback { code = 1, stderr = 'Could not start the configured Oracle client: ' .. argv[1] } end)
end

-- SQL statements end at semicolons outside literals/comments; Oracle blocks
-- end at a slash on its own line. Keep each statement's original line number.
local function statements(text, first_line)
  local out, start, pos = {}, 1, 1
  local block, body = false, nil
  local function push(stop)
    if body then
      local raw = text:sub(start, stop)
      local _, lines = text:sub(1, body - 1):gsub('\n', '')
      local keyword = text:match('^(%a+)', body)
      keyword = keyword and keyword:lower()
      out[#out + 1] = { sql = vim.trim(raw), line = first_line + lines, block = block, query = keyword == 'select' or keyword == 'with' }
    end
    body, block = nil, false
  end
  while pos <= #text do
    local ch, pair = text:sub(pos, pos), text:sub(pos, pos + 1)
    if pair == '--' then
      pos = text:find('\n', pos, true) or (#text + 1)
    elseif pair == '/*' then
      pos = (text:find('*/', pos + 2, true) or #text) + 2
    elseif ch:match('%s') then
      pos = pos + 1
    elseif ch == '/' and text:sub(start, pos - 1):match('\n[ \t]*$') and text:sub(pos + 1):match('^[ \t]*[\r\n]') then
      push(pos - 1)
      pos = pos + 1
      start = pos
    elseif ch == ';' and not block then
      push(pos - 1)
      pos = pos + 1
      start = pos
    else
      if not body then
        local lead = text:sub(pos, pos + 150):lower()
        local word = lead:match('^(%a+)')
        local kind = lead:gsub('^create%s+or%s+replace%s+', 'create '):match('^create%s+(%a+)')
        block = word == 'begin' or word == 'declare' or ({ procedure=true, ['function']=true, package=true, trigger=true, type=true })[kind]
        body = pos
      end
      if pair:lower() == "q'" then
        local open = text:sub(pos + 2, pos + 2)
        local close = ({ ['[']=']', ['{']='}', ['(']=')', ['<']='>' })[open] or open
        pos = (text:find(close .. "'", pos + 3, true) or #text) + 2
      elseif ch == "'" or ch == '"' then
        repeat
          pos = (text:find(ch, pos + 1, true) or #text) + 1
          if text:sub(pos, pos) ~= ch then break end
        until pos > #text
      else
        pos = pos + 1
      end
    end
  end
  push(#text)
  return out
end

local function pageable(sql)
  local start, count = sql:upper():match('()%s+FETCH%s+FIRST%s+(%d+)%s+ROWS?%s+ONLY%s*$')
  local base = start and sql:sub(1, start - 1) or sql
  local ok, parser = pcall(vim.treesitter.get_string_parser, base, 'sql')
  if not ok or not parser then return end
  local root = parser:parse()[1]:root()
  if root:has_error() then return end
  local select_query = false
  for node in root:iter_children() do
    if node:type() == 'statement' then
      for part in node:iter_children() do
        if part:type() == 'keyword_into' then return end
        if part:type() == 'select' or part:type() == 'set_operation' then select_query = true end
      end
    end
  end
  local upper = base:upper()
  for _, pattern in ipairs { '%f[%w_]NEXTVAL%f[^%w_]', '%f[%w_]CURRVAL%f[^%w_]', '%f[%w_]FETCH%s+', '%f[%w_]OFFSET%s+', 'FOR%s+UPDATE' } do
    if upper:find(pattern) then return end
  end
  if select_query then return base, tonumber(count) end
end

function M.cancel()
  if active and active.job then active.job:kill(15) end
  active = nil
end

local function close()
  M.cancel()
  vim.cmd.close()
end

local function window()
  if not result_buf or not vim.api.nvim_buf_is_valid(result_buf) then
    result_buf = vim.api.nvim_create_buf(false, true)
    vim.b[result_buf].dadbod_result = true
    vim.api.nvim_buf_set_name(result_buf, 'Dadbod query result')
    vim.api.nvim_create_autocmd('BufWinLeave', { buffer = result_buf, callback = M.cancel })
    local function map(key, fn, desc) vim.keymap.set('n', key, fn, { buffer = result_buf, desc = desc }) end
    map('M', close, 'Cancel and close result')
    map('<leader>d', close, 'Cancel and close result')
    map('<leader>w', M.export, 'Export this result')
    map('<leader>m', function() M.page(1) end, 'Next result page')
    map('<leader>M', function() M.page(-1) end, 'Previous result page')
    map('<leader>f', function() if shown and shown.filter then shown.filter() end end, 'Filter preview column')
  end
  local win = vim.fn.bufwinid(result_buf)
  if win == -1 then
    vim.cmd 'belowright split'
    vim.api.nvim_win_set_buf(0, result_buf)
    vim.api.nvim_win_set_height(0, math.max(1, vim.o.lines - 10))
  else
    vim.api.nvim_set_current_win(win)
  end
end

local function display(lines)
  vim.bo[result_buf].modifiable = true
  vim.api.nvim_buf_set_lines(result_buf, 0, -1, false, lines)
  vim.bo[result_buf].modifiable = false
  vim.bo[result_buf].modified = false
end

function M.show(result)
  M.cancel()
  window()
  shown = result
  by_source[result.source] = result
  display(result.lines)
  if vim.bo[result_buf].filetype ~= 'csv' then vim.bo[result_buf].filetype = 'csv' end
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
end

-- SQL*Plus suppresses even the CSV header for an empty SELECT. Describe its
-- projection without executing it again; aliases and SELECT * stay accurate.
local function describe_query(url, sql, callback)
  local script = { 'set serveroutput on size unlimited', 'declare', '  c integer := dbms_sql.open_cursor;',
    '  sql_lines dbms_sql.varchar2a;', '  cols dbms_sql.desc_tab3;', '  n integer;', 'begin' }
  local lines = vim.split(sql, '\n', { plain = true })
  for i, line in ipairs(lines) do
    script[#script + 1] = ("sql_lines(%d) := '%s';"):format(i, line:gsub("'", "''"))
  end
  script[#script + 1] = [[
    dbms_sql.parse(c, sql_lines, sql_lines.first, sql_lines.last, true, dbms_sql.native);
    dbms_sql.describe_columns3(c, n, cols);
    dbms_sql.close_cursor(c);
    for i in 1..n loop
      dbms_output.put_line('DADBOD_COL:' || cols(i).col_name);
    end loop;
  end;
/]]
  return M.query(url, table.concat(script, '\n'), callback)
end

local function execute(batch, result)
  M.cancel()
  shown, by_source[result.source] = nil, nil
  window()
  local token = {}
  active = token
  local started = vim.uv.hrtime()
  local status = 'Running query'
  local function update_timer()
    if active ~= token then return end
    local elapsed = (vim.uv.hrtime() - started) / 1e9
    display { ('%s… (%.2fs)'):format(status, elapsed) }
    vim.defer_fn(update_timer, 10)
  end
  local marker = ('DADBOD_STMT_%.0f_'):format(started)
  local script = { 'set markup csv on quote on', 'set long 2000000000', 'set heading on' }
  for i, stmt in ipairs(batch) do
    local sql = stmt.sql
    if stmt.bounded_sql then
      sql = stmt.bounded_sql
    elseif result.size and i == #batch then
      local count = math.min(result.size, (result.limit or math.huge) - result.offset)
      sql = ('%s\nOFFSET %d ROWS FETCH NEXT %d ROWS ONLY'):format(result.base, result.offset, count)
    end
    script[#script + 1] = 'prompt ' .. marker .. i
    script[#script + 1] = sql .. (stmt.block and '\n/' or '\n;')
  end
  local function fail(line, message)
    active = nil
    local summary = ('Query error at line %d: %s'):format(line, message)
    display(vim.split(summary, '\n', { plain = true }))
    local win = vim.fn.bufwinid(result.source)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
      pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
    end
    vim.notify(summary, vim.log.levels.ERROR)
  end
  token.job = M.query(result.url, table.concat(script, '\n'), function(out)
    if active ~= token then return end
    local current, lines = 0, {}
    local client_error, error_line
    for _, line in ipairs(vim.split(out.stdout or '', '\n', { plain = true })) do
      local index = line:match('^' .. marker .. '(%d+)$')
      if index then current, lines = assert(tonumber(index)), {} else lines[#lines + 1] = line end
      if not client_error and line:match('^SP2%-%d+:') then
        client_error, error_line = line, batch[math.max(current, 1)].line
      end
    end
    while lines[1] and not lines[1]:find('%S') do table.remove(lines, 1) end
    while lines[#lines] and not lines[#lines]:find('%S') do table.remove(lines) end
    local stmt = batch[math.max(current, 1)]
    if client_error then return fail(error_line, client_error) end
    local stderr = vim.trim(out.stderr or '')
    if out.code ~= 0 or (out.signal or 0) ~= 0 or current ~= #batch or (#lines == 0 and stderr ~= '') then
      local message = vim.trim(table.concat(lines, '\n') .. '\n' .. (out.stderr or ''))
      if message == '' then message = ('SQL*Plus exited without a result (exit code %s, signal %s)'):format(out.code, out.signal or 0) end
      return fail(stmt.line, message)
    end
    if stderr ~= '' then vim.notify(stderr, vim.log.levels.WARN) end
    local function report_time(note)
      local elapsed = (vim.uv.hrtime() - started) / 1e9
      vim.notify(('Query executed in %.2f seconds'):format(elapsed) .. (note or ''))
    end
    local function finish(rows, note)
      active = nil
      result.lines = rows
      M.show(result)
      if result.remember then result.remember(result) end
      report_time(note)
    end
    if #lines > 0 then
      finish(lines)
    elseif stmt.query then
      status = 'No rows returned. Reading column headers'
      display { status .. '…' }
      token.job = describe_query(result.url, stmt.sql, function(meta)
        if active ~= token then return end
        local names = {}
        for name in ('\n' .. (meta.stdout or '')):gmatch('\nDADBOD_COL:([^\r\n]+)') do
          names[#names + 1] = '"' .. name:gsub('"', '""') .. '"'
        end
        if meta.code ~= 0 or #names == 0 then
          return fail(stmt.line, 'No rows returned; could not read column headers. ' .. vim.trim((meta.stdout or '') .. '\n' .. (meta.stderr or '')))
        end
        finish({ table.concat(names, ',') }, '\nNo rows returned')
      end)
    else
      active = nil
      display { 'Statement completed; no result set.' }
      report_time()
    end
  end)
  update_timer()
end

function M.sample(result)
  execute({ { sql = result.base, line = 1, query = true } }, result)
end

function M.page(direction)
  if not shown or not shown.size then return vim.notify('No paged result') end
  local offset = shown.offset + direction * shown.size
  if offset < 0 or (shown.limit and offset >= shown.limit) then return vim.notify('Reached the query page limit') end
  M.sample(vim.tbl_extend('force', shown, { offset = offset }))
end

function M.run(selected, full)
  local lines, first = vim.api.nvim_buf_get_lines(0, 0, -1, false), 1
  if selected then
    local a, b = vim.fn.getpos('v'), vim.fn.getpos('.')
    lines, first = vim.fn.getregion(a, b, { type = vim.fn.mode() }), math.min(a[2], b[2])
    vim.cmd.normal { vim.keycode('<Esc>'), bang = true }
  end
  local batch = statements(table.concat(lines, '\n') .. '\n', first)
  if #batch == 0 then return vim.notify('No query to execute') end
  local last = batch[#batch]
  local result = { url = M.connection(), source = vim.api.nvim_get_current_buf(), statement = last, offset = 0 }
  if not full then
    local size = vim.g.dadbod_query_page_size or vim.g.dbee_query_page_size or 50
    if type(size) ~= 'number' or size < 1 or size ~= math.floor(size) then
      return vim.notify('Query page size must be a positive integer', vim.log.levels.ERROR)
    end
    for _, stmt in ipairs(batch) do
      local base, limit = pageable(stmt.sql)
      if base and stmt == last then result.base, result.limit, result.size = base, limit, size
      elseif base then stmt.bounded_sql = base .. ('\nFETCH FIRST %d ROWS ONLY'):format(math.min(size, limit or size)) end
    end
  end
  execute(batch, result)
end

function M.full()
  if vim.bo.filetype == 'sql' or vim.bo.filetype == 'plsql' then return M.run(false, true) end
  if vim.api.nvim_get_current_buf() ~= result_buf then return vim.notify('Open a query buffer or its result first') end
  if not shown or not shown.size then return vim.notify('No paged query selected') end
  local stmt = shown.statement or { sql = shown.base, line = 1, query = true }
  execute({ stmt }, { url = shown.url, source = shown.source, statement = stmt })
end

function M.export()
  local buf = vim.api.nvim_get_current_buf()
  local result = buf == result_buf and shown or by_source[buf]
  if not result or not vim.api.nvim_buf_is_valid(result.source) then return vim.notify('No completed query result to export') end
  local name = vim.api.nvim_buf_get_name(result.source)
  local path = vim.fn.fnamemodify(name, ':r') .. '.csv'
  if name == '' or name == path then return vim.notify('Give the query a filename distinct from the export') end
  local fd, tmp = vim.uv.fs_mkstemp(path .. '.XXXXXX')
  if not fd then return vim.notify(tostring(tmp), vim.log.levels.ERROR) end
  vim.uv.fs_close(fd)
  local ok, err = pcall(vim.fn.writefile, result.lines, tmp)
  if ok and err == 0 then ok, err = vim.uv.fs_rename(tmp, path) else ok = false end
  if not ok then vim.uv.fs_unlink(tmp); return vim.notify('Export failed: ' .. tostring(err), vim.log.levels.ERROR) end
  vim.notify('Wrote ' .. path)
end

vim.api.nvim_create_autocmd('BufWipeout', { callback = function(ev) by_source[ev.buf] = nil end })
return M
