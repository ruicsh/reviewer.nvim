if vim.g.loaded_revue then
  return
end
vim.g.loaded_revue = true

require("revue").setup()
