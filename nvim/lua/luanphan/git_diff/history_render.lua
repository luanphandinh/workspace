-- Custom Diffview file history panel renderer: leads each commit row with its title,
-- then refs, author and date so narrow sidebars stay readable.
local M = {}

---@param panel table
function M.render(panel)
  if not panel.render_data then return end
  local config = require("diffview.config").get_config()
  local hl = require("diffview.hl")
  local utils = require("diffview.utils")
  panel.render_data:clear()

  local comp = panel.components.header.comp
  comp:add_text(vim.fn.fnamemodify(panel.adapter.ctx.toplevel, ":~"), "DiffviewFilePanelRootPath")
  comp:ln()
  local path_args = table.concat(panel.log_options.single_file.path_args, " ")
  local first = panel.entries[1] and panel.entries[1].files[1]
  if panel.single_file and first then
    comp:add_text(hl.get_file_icon(first.basename, first.extension))
    if #first.parent_path > 0 then comp:add_text(first.parent_path .. "/", "DiffviewFilePanelPath") end
    comp:add_text(first.basename, "DiffviewFilePanelFileName")
    comp:ln()
  elseif not panel.single_file and path_args ~= "" then
    comp:add_text("Showing history for: ", "DiffviewFilePanelPath")
    comp:add_text(path_args, "DiffviewFilePanelFileName")
    comp:ln()
  end
  local range = panel:get_log_options().rev_range
  if range and range ~= "" then
    comp:add_text("Revision range: ", "DiffviewFilePanelPath")
    comp:add_text(range, "DiffviewFilePanelFileName")
    comp:ln()
  end
  if panel.option_mapping then
    comp:add_text("Options: ", "DiffviewFilePanelPath")
    comp:add_text(panel.option_mapping, "DiffviewFilePanelCounter")
    comp:ln()
  end
  if config.show_help_hints and panel.help_mapping then
    comp:add_text("Help: ", "DiffviewFilePanelPath")
    comp:add_text(panel.help_mapping, "DiffviewFilePanelCounter")
    comp:ln()
  end

  comp = panel.components.log.title.comp
  comp:add_line()
  comp:add_text("File History ", "DiffviewFilePanelTitle")
  comp:add_text("(" .. #panel.entries .. ")", "DiffviewFilePanelCounter")
  if panel.updating then comp:add_text(" (Updating...)", "DiffviewDim1") end
  comp:ln()

  local rows = panel.components.log.entries
  for index, entry in ipairs(panel.entries) do
    if index > #rows or (panel.updating and index > 128) then break end
    local row = rows[index]
    comp = row.commit.comp
    if not entry.single_file then
      comp:add_text((entry.folded and config.signs.fold_closed or config.signs.fold_open) .. " ", "CursorLineNr")
    end
    local subject = utils.str_trunc(entry.commit.subject, 72)
    comp:add_text(subject == "" and "[empty message]" or subject,
      panel.cur_item[1] == entry and "DiffviewFilePanelSelected" or "DiffviewFilePanelFileName")
    if entry.commit.reflog_selector then
      comp:add_text(" " .. entry.commit.reflog_selector, "DiffviewReflogSelector")
    end
    if entry.commit.ref_names then comp:add_text((" (%s)"):format(entry.commit.ref_names), "DiffviewReference") end
    local old = os.difftime(os.time(), entry.commit.time) > 60 * 60 * 24 * 30 * 3
    comp:add_text(" " .. entry.commit.author .. ", " .. (old and entry.commit.iso_date or entry.commit.rel_date),
      "DiffviewFilePanelPath")
    comp:ln()

    if not entry.single_file and not entry.folded then
      comp = row.files.comp
      for file_index, file in ipairs(entry.files) do
        comp:add_text(file_index == #entry.files and "└   " or "│   ", "DiffviewNonText")
        if file:is_null_entry() then
          comp:add_text("No diff", file.active and "DiffviewFilePanelSelected" or "DiffviewFilePanelFileName")
        else
          if file.status then
            comp:add_text(file.status .. " ", hl.get_git_hl(file.status))
          else
            comp:add_text("- ", "DiffviewNonText")
          end
          comp:add_text(hl.get_file_icon(file.basename, file.extension))
          if #file.parent_path > 0 then comp:add_text(file.parent_path .. "/", "DiffviewFilePanelPath") end
          comp:add_text(file.basename, file.active and "DiffviewFilePanelSelected" or "DiffviewFilePanelFileName")
        end
        comp:ln()
      end
    end
  end
end

return M
