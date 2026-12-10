local sql = { 'sql', 'plsql' }
local function runner() return require 'custom.dadbod-runner' end
local function preview() return require 'custom.dadbod-preview' end

return {
  {
    'kristijanhusak/vim-dadbod-ui',
    dependencies = { 'tpope/vim-dadbod', 'kristijanhusak/vim-dadbod-completion' },
    ft = sql,
    cmd = { 'DB', 'DBUI', 'DBUIToggle', 'DBUIFindBuffer', 'DBUIAddConnection', 'DbeeRunFull', 'DadbodRunFull' },
    init = function()
      vim.g.db_ui_execute_on_save = 0
      vim.g.db_ui_use_nerd_fonts = 1
      vim.g.db_ui_table_helpers = { oracle = { List = 'SELECT * FROM "{schema}"."{table}" FETCH FIRST 50 ROWS ONLY;' } }
      -- Register before the completion plugin's FileType hook so ordinary
      -- query files get a connection without a second SQL*Plus login.
      vim.api.nvim_create_autocmd('FileType', {
        pattern = sql,
        callback = function(ev)
          if vim.b[ev.buf].db then return end
          local default = require('custom.db-connections').get()[1]
          if default then vim.b[ev.buf].db = default.url end
        end,
      })
    end,
    config = function()
      -- Upstream's Oracle templates wrap SQL in `echo "..." |`. Its job
      -- runner now sends these strings to SQL*Plus on stdin, without a shell.
      vim.cmd [[
        let s:ora = vim_dadbod_completion#schemas#get('oracle')
        if s:ora.column_query =~# '^echo '
          let s:settings = "set define off\nset pagesize 0\nset feedback off\nset linesize 32767\n"
          let s:columns = s:settings . "SELECT 'DBROW:' || c.table_name || chr(31) || c.column_name FROM all_tab_columns c JOIN all_users u ON u.username=c.owner WHERE u.common='NO'"
          let s:ora.column_query = s:columns . ";\nexit\n"
          let s:ora.table_column_query = {table -> s:columns . " AND c.table_name='" . substitute(table, "'", "''", 'g') . "';\nexit\n"}
          let s:ora.count_column_query = s:settings . "SELECT 'DBCOUNT:' || COUNT(*) FROM all_tab_columns c JOIN all_users u ON u.username=c.owner WHERE u.common='NO';\nexit\n"
          let s:ora.count_parser = {lines -> str2nr(matchstr(join(lines, "\n"), 'DBCOUNT:\s*\zs\d\+'))}
          let s:ora.schemas_query = s:settings . "SELECT DISTINCT 'DBROW:' || o.owner || chr(31) || o.object_name FROM all_objects o JOIN all_users u ON u.username=o.owner WHERE u.common='NO' AND o.object_type IN ('TABLE','VIEW','MATERIALIZED VIEW');\nexit\n"
          let s:ora.schemas_parser = {lines -> map(filter(copy(lines), 'v:val =~# "DBROW:"'), {_, line -> split(substitute(line, '^.\{-}DBROW:', '', ''), nr2char(31))})}
          let s:ora.column_parser = s:ora.schemas_parser
        endif
      ]]
      local connections = require('custom.db-connections').get()
      local dbs = {}
      for _, conn in ipairs(connections) do
        dbs[conn.name] = conn.url
      end
      vim.g.dbs = dbs
      if connections[1] then vim.g.dadbod_default_connection = connections[1].name end
      for _, name in ipairs { 'DbeeRunFull', 'DadbodRunFull' } do
        vim.api.nvim_create_user_command(name, function() runner().full() end, {})
      end
      vim.api.nvim_create_autocmd('FileType', {
        pattern = { 'dbui', 'dbout' },
        callback = function(ev)
          for _, key in ipairs { '<leader>d', 'M' } do
            vim.keymap.set('n', key, function()
              runner().cancel()
              if vim.bo.filetype == 'dbui' then
                vim.cmd.DBUIToggle()
              else
                vim.cmd.bdelete { bang = true }
              end
            end, { buffer = ev.buf, desc = 'Close database window' })
          end
        end,
      })
    end,
    keys = {
      { '<leader>o', '<cmd>DBUIToggle<cr>', desc = 'Database drawer' },
      { '<leader>r', function() runner().run() end, ft = sql, desc = 'Execute query buffer' },
      { '<leader>r', function() runner().run(true) end, ft = sql, mode = 'x', desc = 'Execute selected query' },
      { '<leader>w', function() runner().export() end, ft = sql, desc = 'Export query result' },
      { 'grd', function() preview().under_cursor() end, ft = sql, desc = 'Preview table or jump to query definition' },
      { '<leader>T', function() preview().tables() end, desc = 'Find table or view' },
      { '<leader>l', function() preview().columns() end, desc = 'Find column' },
      { '<leader>L', function() preview().columns(true) end, ft = sql, desc = 'Refresh and find column' },
      { '<leader>J', function() preview().matching_tables() end, ft = sql, desc = 'Find tables containing columns' },
      { '<leader>R', function() preview().clear() end, ft = sql, desc = 'Clear table and preview caches' },
    },
  },
}
