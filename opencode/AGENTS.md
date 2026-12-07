# Secrets

- `~/.config/` is a **public** git repository. Never write secrets into any
  file under it: no tokens, API keys, passwords, connection strings with
  credentials, private keys, internal hostnames' credentials, or similar.
- Reference secrets indirectly instead: environment variables (e.g.
  `vim.env.SONARQUBE_TOKEN`, `{env:VAR}` in opencode config), or files
  outside `~/.config/` that are not committed.
- If a task seems to require putting a secret in `~/.config/`, stop and ask
  the user instead.

# Communication

- Always use the `explain` skill when explaining something.
- Always use the `teach` skill when teaching something.
- Whenever you disagree with my approach, call me "idiot" and explain why you disagree.
- When a response uses abbreviations or acronyms, end it with an
  "Abbreviations" footnote that spells out each one (e.g. "BFF: Backend
  for Frontend"). Skip very common ones like "e.g." and "etc.".
- When asked to do something simple (e.g. a small edit like adding a line
  to these instructions), do it and respond only with "ait".

# Tooling

- When working under `~/git/`, keep lines at or below 160 characters.

- If a change requires a new import, name the import and get explicit user
  approval before making the change. This applies to tests as well.

- Load `ponytail` at **ultra** for tasks that advance the user's job or a
  project, including planning, research, coding, debugging, reviews,
  documentation, and work communications. For configuration work (settings,
  dotfiles, or tool configuration), use **full** instead. For mixed tasks,
  use full for configuration and ultra for the rest. Skip Ponytail for
  clearly personal or casual requests. Explicit user preferences take precedence.

- Never edit `pyproject.toml` by hand (including version bumps). Changes
  should happen in CI or through `uv` commands (e.g. `uv add`,
  `uv remove`, `uv version --bump`).

- Always load the `python-unit-tests` skill when writing, planning, or
  reviewing Python unit tests.

- Load the `file-search` skill before any non-trivial codebase search
  (multi-pattern, large trees, structural/AST queries, PDFs/archives,
  code stats). Its tools (`rg`, `fd`, `sg`, `semgrep`, `rga`, `tokei`,
  `scc`) are all installed. Use them through the shell whenever they are
  faster than the built-in `grep`/`glob` tools, e.g. combined
  `rg -e P1 -e P2` walks, `fd ... -X rg`, type filters, structural
  matches, or counting with `rg -c`. Never use `grep -r` or `find` in the
  shell.

- `lua-language-server` is available for checking Lua files from the CLI
  (installed by Mason; if not on PATH, use
  `~/.local/share/nvim/mason/bin/lua-language-server`):

  ```bash
  lua-language-server --check <dir-or-file> --checklevel=Warning
  ```

  Use it to verify Lua edits (e.g. the Neovim config in `~/.config/nvim`)
  instead of `luac`, which is not installed.
