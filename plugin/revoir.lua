if vim.g.loaded_revoir then
  return
end
vim.g.loaded_revoir = true

require("revoir").setup()
