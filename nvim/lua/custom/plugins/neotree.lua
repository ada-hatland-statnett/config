-- neo-tree config
local function copy_windows_files(state, nodes)
  local paths = {}
  for _, node in ipairs(nodes) do
    if node.path and state.clipboard[node.id] and state.clipboard[node.id].action == 'copy' then
      local result = vim.system({ 'wslpath', '-w', node.path }):wait()
      if result.code ~= 0 then return vim.notify(result.stderr, vim.log.levels.ERROR) end
      table.insert(paths, (result.stdout:gsub('\n$', '')))
    end
  end
  if #paths == 0 then return end

  local result = vim.system({
    '/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe',
    '-NoProfile', '-NonInteractive', '-STA', '-Command',
    [[$ErrorActionPreference = 'Stop'; [Console]::InputEncoding = [Text.Encoding]::UTF8;]]
      .. [[ Set-Clipboard -LiteralPath (ConvertFrom-Json ([Console]::In.ReadToEnd()))]],
  }, { stdin = vim.json.encode(paths) }):wait()
  if result.code ~= 0 then vim.notify(result.stderr, vim.log.levels.ERROR) end
end

return {
  {
    'nvim-neo-tree/neo-tree.nvim',
    branch = 'v3.x',
    cmd = 'Neotree',
    keys = {
      { '<leader>e', '<cmd>Neotree toggle<cr>', desc = 'Neo-tree: toggle' },
    },
    dependencies = {
      'nvim-lua/plenary.nvim',
      'MunifTanjim/nui.nvim',
      'nvim-tree/nvim-web-devicons',
      'antosha417/nvim-lsp-file-operations',
      'folke/snacks.nvim',
    },
    opts = {
      -- Allow opening files into a terminal window (replacing it) instead of
      -- forcing a new split. Default includes 'terminal', which caused files to
      -- open in a separate split alongside the terminal window.
      open_files_do_not_replace_types = { 'Trouble', 'qf', 'Outline' },
      filesystem = {
        commands = {
          copy_windows_files = function(state)
            local node = state.tree:get_node()
            state.commands.copy_to_clipboard(state)
            copy_windows_files(state, { node })
          end,
          copy_windows_files_visual = function(state, nodes)
            state.commands.copy_to_clipboard_visual(state, nodes)
            copy_windows_files(state, nodes)
          end,
        },
        follow_current_file = { enabled = true },
        filtered_items = { hide_gitignored = false },
        window = {
          width = 70,
          mappings = {
            ['<cr>'] = 'open',
            ['o'] = 'open',
            ['y'] = vim.fn.has 'wsl' == 1 and 'copy_windows_files' or 'copy_to_clipboard',
            ['l'] = 'open',
            ['s'] = 'open_split',
            ['v'] = 'open_vsplit',
            ['S'] = function(state)
              local node = state.tree:get_node()
              if not node or node.type ~= 'file' then return end
              local bufnr = vim.fn.bufnr(node.path)
              if bufnr == -1 or not vim.api.nvim_buf_is_loaded(bufnr) then
                vim.notify('Not open in a buffer: ' .. node.name, vim.log.levels.INFO)
                return
              end
              vim.api.nvim_buf_call(bufnr, function() vim.cmd 'silent write' end)
              vim.notify('Saved ' .. node.name)
            end,
            ['<space>'] = 'none',
            ['<tab>'] = 'focus_preview',
            ['e'] = 'none',
          },
        },
      },
    },
  },
}
