-- Bootstrap lazy.nvim
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", lazyrepo, lazypath })
  if vim.v.shell_error ~= 0 then
    vim.api.nvim_echo({
      { "Failed to clone lazy.nvim:\n", "ErrorMsg" },
      { out, "WarningMsg" },
      { "\nPress any key to exit..." },
    }, true, {})
    vim.fn.getchar()
    os.exit(1)
  end
end
vim.opt.rtp:prepend(lazypath)

-- Make sure to setup `mapleader` and `maplocalleader` before
-- loading lazy.nvim so that mappings are correct.
-- This is also a good place to setup other settings (vim.opt)
-- NOTE: This is taken care of by 'set'
-- require("config.set")
-- NOTE: require("config.set") has been oved to init.lua

-- Setup lazy.nvim
require("lazy").setup({
  spec = {
    -- import your plugins
    -- NOTE: this setup looks for plugins in ~/.config/nvim/lua/plugins
    -- Be sure to update note if the setting below is changed
    { import = "plugins" },
  },
  change_detection = { notify = false },
  -- Configure any other settings here. See the documentation for more details.
  -- colorscheme that will be used when installing plugins.
  install = { colorscheme = { "habamax" } },
  -- automatically check for plugin updates
  checker = { enabled = true },
  -- No plugin here needs LuaRocks packages (plenary's only one, luassert,
  -- is bundled). Left on, lazy tries to build Lua + LuaRocks via hererocks,
  -- which fails without python and readline headers (e.g. on NixOS) and
  -- loops until "Too many rounds of missing plugins". Re-enable if a plugin
  -- ever needs a rock.
  rocks = { enabled = false },
})
