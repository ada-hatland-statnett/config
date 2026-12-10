-- SQL runner for nvim-dbee that mimics SQL Developer / DBeaver:
-- runs the whole buffer statement-by-statement and, on the first failure,
-- reports the exact buffer line of the failing statement.
--
-- Backend state machine (from nvim-dbee/dbee/core/call.go):
--   executing -> executing_failed                     (error before results)
--   executing -> retrieving -> retrieving_failed       (error while draining)
--   executing -> retrieving -> archived                (success, terminal)
-- A successful call always reaches `archived`, driven by the backend goroutine
-- independent of the UI, so waiting on it is reliable.

local M = {}

local TERM_FAIL = { executing_failed = true, retrieving_failed = true, archive_failed = true, canceled = true }
local TERM_OK = { archived = true }

-- Safety net: if no terminal event arrives within this window, give up so the
-- runner can never get permanently stuck. Set high so long-running queries are
-- never aborted; this only recovers from a genuinely stuck state.
local STATEMENT_TIMEOUT_MS = 3600000 -- 1 hour

--------------------------------------------------------------------------------
-- Statement splitting (semicolon-aware; ignores ; in '...' strings and -- comments)
--------------------------------------------------------------------------------

--- @param lines string[]
--- @return { sql: string, line: integer }[]
local function split_statements(lines)
  local text = table.concat(lines, '\n')

  -- map each byte position to its 1-based buffer line
  local char_line = {}
  do
    local lnum = 1
    for pos = 1, #text do
      char_line[pos] = lnum
      if text:sub(pos, pos) == '\n' then lnum = lnum + 1 end
    end
  end

  -- blank out -- line comments (keep newlines so the line map stays valid)
  do
    local out = {}
    local in_string = false
    local i, len = 1, #text
    while i <= len do
      local ch = text:sub(i, i)
      if in_string then
        out[#out + 1] = ch
        if ch == "'" then
          if text:sub(i + 1, i + 1) == "'" then
            out[#out + 1] = "'"
            i = i + 1
          else
            in_string = false
          end
        end
      else
        if ch == '-' and text:sub(i + 1, i + 1) == '-' then
          local nl = text:find('\n', i, true) or (len + 1)
          for _ = i, nl - 1 do
            out[#out + 1] = ' '
          end
          i = nl - 1
        else
          out[#out + 1] = ch
          if ch == "'" then in_string = true end
        end
      end
      i = i + 1
    end
    text = table.concat(out)
  end

  local statements = {}
  local in_string = false
  local seg_start = 1

  local function push(seg_end)
    local raw = text:sub(seg_start, seg_end)
    local trimmed = vim.trim(raw)
    if trimmed ~= '' then
      local offset = raw:find '%S'
      local start_pos = seg_start + (offset and (offset - 1) or 0)
      statements[#statements + 1] = { sql = trimmed, line = char_line[start_pos] or 1 }
    end
  end

  local i, len = 1, #text
  while i <= len do
    local ch = text:sub(i, i)
    if in_string then
      if ch == "'" then
        if text:sub(i + 1, i + 1) == "'" then
          i = i + 1
        else
          in_string = false
        end
      end
    else
      if ch == "'" then
        in_string = true
      elseif ch == ';' then
        push(i - 1)
        seg_start = i + 1
      end
    end
    i = i + 1
  end
  push(len)

  return statements
end

--------------------------------------------------------------------------------
-- Sequential execution
--------------------------------------------------------------------------------

-- A single persistent listener is registered once (dbee has no unregister API).
local active = nil
local displayed_page
local result_source_buf

-- The SQL grammar doesn't parse Oracle's FETCH FIRST. Peel off only a plain
-- trailing row count; the base SELECT still has to parse in full below.
local function pageable_sql(sql)
  local start, count = sql:upper():match('()%s+FETCH%s+FIRST%s+(%d+)%s+ROWS?%s+ONLY%s*;?%s*$')
  if start then sql = sql:sub(1, start - 1) end
  local parser = vim.treesitter.get_string_parser(sql, 'sql', { error = false })
  if not parser then return end
  local root = parser:parse()[1]:root()
  if root:has_error() then return end
  local statement
  for node in root:iter_children() do
    if node:type() == 'statement' then
      if statement then return end
      statement = node
    end
  end
  if not statement then return end
  local select_query = false
  for node in statement:iter_children() do
    local kind = node:type()
    if kind == 'select' or kind == 'set_operation' then select_query = true end
    if kind == 'keyword_into' then return end
  end
  if not select_query then return end
  local text = vim.treesitter.get_node_text(statement, sql)
  local upper = text:upper()
  if upper:match('%f[%w_]NEXTVAL%f[^%w_]') or upper:match('%f[%w_]CURRVAL%f[^%w_]')
    or upper:match('%f[%w_]FETCH%s+') or upper:match('%f[%w_]OFFSET%s+') or upper:match('%f[%w_]FOR%s+UPDATE%f[^%w_]') then return end
  -- Preserve leading hints/comments; exclude the statement terminator and trailing comments.
  local _, _, last = statement:end_()
  if start and sql:sub(last + 1):find('%S') then return end
  return sql:sub(1, last), tonumber(count)
end

local listener_registered = false
local exec_current, dispatch

function M.cancel()
  local run = active
  active = nil -- discard queued statements before asking dbee to stop the call
  local ui = require 'dbee.api.ui'
  local shown = ui.is_loaded() and ui.result_get_call()
  local core = require 'dbee.api.core'
  local function cancel(id)
    local ok, err = pcall(core.call_cancel, id)
    if not ok then vim.notify('Could not cancel query: ' .. tostring(err), vim.log.levels.WARN) end
  end
  if run and run.current_call_id and not run.handled then cancel(run.current_call_id) end
  if shown and not TERM_OK[shown.state] and not TERM_FAIL[shown.state] and (not run or shown.id ~= run.current_call_id) then
    cancel(shown.id)
  end
end

local function finish_ok(total)
  active = nil
  vim.notify(string.format('Executed %d statement(s) successfully', total), vim.log.levels.INFO)
end

local function finish_fail(stmt, err)
  local run = active
  active = nil
  if run.opened_layout and run.dbee.is_open() then run.dbee.close() end
  local win = vim.fn.bufwinid(run.source_buf)
  if win ~= -1 then
    vim.api.nvim_set_current_win(win)
    pcall(vim.api.nvim_win_set_cursor, win, { stmt.line, 0 })
  end
  vim.notify(string.format('SQL error at line %d:\n%s\n\n> %s', stmt.line, err, stmt.sql:gsub('%s+', ' '):sub(1, 120)), vim.log.levels.ERROR)
end

function exec_current(a)
  if active ~= a then return end

  if a.idx > #a.statements then
    finish_ok(#a.statements)
    return
  end

  local stmt = a.statements[a.idx]
  local is_last = a.idx == #a.statements
  a.handled = false
  a.token = (a.token or 0) + 1
  local my_token = a.token

  local query = stmt.sql
  local page
  a.wrapped = false
  if a.page_size then
    local base, limit = pageable_sql(query)
    if base then
      local offset = a.offset or 0
      local stop = math.min(offset + a.page_size, limit or math.huge)
      -- Oracle can use a COUNT STOPKEY plan here instead of ranking the entire join.
      query = ('SELECT * FROM (\n%s\n) WHERE ROWNUM <= %d'):format(base, stop)
      if offset > 0 then query = query .. (' OFFSET %d ROWS'):format(offset) end
      a.wrapped = not a.use_fetch_clause
      if a.use_fetch_clause then
        -- An inline view requires unique output names; a top-level SELECT doesn't.
        query = ('%s\nOFFSET %d ROWS FETCH NEXT %d ROWS ONLY'):format(base, offset, stop - offset)
      end
      if is_last then
        page = { stmt = stmt, size = a.page_size, offset = offset, limit = limit, conn_id = a.conn_id, source_buf = a.source_buf }
        vim.notify(('Query limited to %d rows (offset %d)'):format(stop - offset, offset))
      end
    end
  end
  local ok, call = pcall(a.core.connection_execute, a.conn_id, query)
  if active ~= a then
    if ok and call and call.id then a.core.call_cancel(call.id) end
    return
  end
  if not ok or not call or not call.id then
    finish_fail(stmt, ok and 'failed to start execution' or tostring(call))
    return
  end
  a.current_call_id = call.id

  -- Show the result panel for the final statement (matches single-run behavior).
  if is_last then
    if page then page.call_id = call.id end
    displayed_page = page
    pcall(a.ui.result_set_call, call)
  end

  -- If the call already reached a terminal state synchronously, handle it.
  if call.state and (TERM_FAIL[call.state] or TERM_OK[call.state]) then
    vim.schedule(function()
      if active == a and not a.handled then dispatch(call) end
    end)
  end

  -- Safety timeout in case no terminal event ever arrives.
  vim.defer_fn(function()
    if active == a and not a.handled and a.token == my_token then finish_fail(stmt, 'timed out waiting for result') end
  end, STATEMENT_TIMEOUT_MS)
end

-- `call` is a CallDetails table: { id, state, error, ... }
function dispatch(call)
  local a = active
  if not a or a.handled then return end
  if not call or call.id ~= a.current_call_id then return end

  local stmt = a.statements[a.idx]

  if TERM_FAIL[call.state] then
    a.handled = true
    if a.wrapped and call.state == 'executing_failed' and (call.error or ''):find('ORA-00918', 1, true) then
      a.use_fetch_clause = true
      vim.schedule(function() exec_current(a) end)
      return
    end
    finish_fail(stmt, call.error or call.state or 'unknown error')
  elseif TERM_OK[call.state] then
    a.handled = true
    if a.idx == #a.statements and vim.api.nvim_buf_is_valid(a.source_buf) then
      result_source_buf = a.source_buf
      vim.b[a.source_buf].dbee_result_id = call.id
    end
    a.use_fetch_clause = false
    a.idx = a.idx + 1
    vim.schedule(function() exec_current(a) end)
  end
end

local function run_statements(statements, options)
  options = options or {}
  local ok, dbee = pcall(require, 'dbee')
  if not ok then
    vim.notify('dbee not available', vim.log.levels.ERROR)
    return
  end

  local core = require 'dbee.api.core'
  local ui = require 'dbee.api.ui'

  local conn = core.get_current_connection()
  if not conn then
    vim.notify('No active dbee connection. Open dbee and select one.', vim.log.levels.WARN)
    return
  end

  if #statements == 0 then
    vim.notify('No SQL statements found in buffer', vim.log.levels.WARN)
    return
  end

  local size = options.size or vim.g.dbee_query_page_size or 200
  if type(size) ~= 'number' or size < 1 or size ~= math.floor(size) then
    vim.notify('dbee_query_page_size must be a positive integer', vim.log.levels.ERROR)
    return
  end
  M.cancel()
  displayed_page = nil
  local source_buf = options.source_buf or vim.api.nvim_get_current_buf()
  if vim.api.nvim_buf_is_valid(source_buf) then vim.b[source_buf].dbee_result_id = nil end
  local opened_layout = not dbee.is_open()
  if opened_layout then dbee.open() end
  local result_win = vim.fn.bufwinid('dbee-result')
  if result_win ~= -1 then vim.api.nvim_set_current_win(result_win) end

  if not listener_registered then
    core.register_event_listener('call_state_changed', function(data) dispatch(data and data.call) end)
    listener_registered = true
  end

  active = {
    source_buf = source_buf,
    page_size = conn.type == 'oracle' and not options.full and size or nil,
    offset = options.offset,
    opened_layout = opened_layout,
    dbee = dbee,
    core = core,
    ui = ui,
    conn_id = conn.id,
    statements = statements,
    idx = 1,
    handled = false,
    current_call_id = nil,
    token = 0,
  }

  exec_current(active)
end

-- Only page the query owning this result. A table preview or call-log entry
-- may have replaced it since the last run.
local function current_page()
  if not displayed_page then return end
  local shown = require('dbee.api.ui').result_get_call()
  local conn = require('dbee.api.core').get_current_connection()
  if shown and shown.id == displayed_page.call_id and conn and conn.id == displayed_page.conn_id then return displayed_page end
end

function M.change_page(direction)
  local page = current_page()
  if not page then return false end
  local offset = page.offset + direction * page.size
  if offset < 0 then
    vim.notify('Already on the first query page')
  elseif page.limit and offset >= page.limit then
    vim.notify('Reached the row limit in the query')
  else
    run_statements({ page.stmt }, { size = page.size, offset = offset, source_buf = page.source_buf })
  end
  return true
end

function M.run_full_result()
  local page = current_page()
  if page then
    run_statements({ page.stmt }, { full = true, source_buf = page.source_buf })
  else
    vim.notify('No paged query selected', vim.log.levels.WARN)
  end
end

function M.write_csv()
  local buf = vim.api.nvim_get_current_buf()
  local from_result = vim.bo[buf].filetype == 'dbee'
  if from_result then buf = result_source_buf end
  local id = buf and vim.api.nvim_buf_is_valid(buf) and vim.b[buf].dbee_result_id
  if from_result and id then
    local shown = require('dbee.api.ui').result_get_call()
    if not shown or shown.id ~= id then id = nil end
  end
  if not id then return vim.notify('No completed query result to export', vim.log.levels.WARN) end
  local query = vim.api.nvim_buf_get_name(buf)
  if query == '' then return vim.notify('Give the query buffer a filename before exporting', vim.log.levels.WARN) end

  local path = vim.fn.fnamemodify(query, ':r') .. '.csv'
  if path == query then return vim.notify('Export would overwrite the query file', vim.log.levels.WARN) end
  local fd, temp = vim.uv.fs_mkstemp(path .. '.XXXXXX')
  if not fd then return vim.notify(tostring(temp), vim.log.levels.ERROR) end
  vim.uv.fs_close(fd)
  local ok, err = pcall(require('dbee.api.core').call_store_result, id, 'csv', 'file', { from = 0, to = -1, extra_arg = temp })
  if ok then ok, err = vim.uv.fs_rename(temp, path) end
  if not ok then
    vim.uv.fs_unlink(temp)
    return vim.notify('CSV export failed: ' .. tostring(err), vim.log.levels.ERROR)
  end
  vim.notify('Wrote ' .. path)
end

--- Run the entire buffer, stopping at the first error.
function M.run_buffer(full)
  run_statements(split_statements(vim.api.nvim_buf_get_lines(0, 0, -1, false)), { full = full })
end

--- Run the current visual selection as a single call.
function M.run_selection()
  local anchor, cursor = vim.fn.getpos('v'), vim.fn.getpos('.')
  local selection = vim.fn.getregion(anchor, cursor, { type = vim.fn.mode() })
  vim.cmd.normal { vim.keycode('<Esc>'), bang = true }
  local query = table.concat(selection, '\n')
  if vim.trim(query) == '' then
    vim.notify('Selection is empty', vim.log.levels.WARN)
    return
  end

  run_statements({ { sql = query, line = math.min(anchor[2], cursor[2]) } })
end

return M
