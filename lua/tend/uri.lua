--- Neovim 0.11/0.12/0.13 compatibility wrapper for URI helpers.
--- Neovim 0.13 moved `vim.uri_*` to `vim.uri.*` (old names deprecated).
local M = {}

--- Looked up per call; `rawget` avoids undefined-field on versions without it.
--- @return table|nil uri
local function get_vim_uri()
    --- @type table|nil
    return rawget(vim, "uri")
end

--- @param path string
--- @return string uri
function M.from_fname(path)
    local u = get_vim_uri()
    if u and u.from_fname then
        return u.from_fname(path)
    end
    --- @diagnostic disable-next-line: deprecated
    return vim.uri_from_fname(path)
end

--- @param uri string
--- @return string path
function M.to_fname(uri)
    local u = get_vim_uri()
    if u and u.to_fname then
        return u.to_fname(uri)
    end
    --- @diagnostic disable-next-line: deprecated
    return vim.uri_to_fname(uri)
end

--- @param bufnr integer
--- @return string uri
function M.from_bufnr(bufnr)
    local u = get_vim_uri()
    if u and u.from_buf then
        return u.from_buf(bufnr)
    end
    --- @diagnostic disable-next-line: deprecated
    return vim.uri_from_bufnr(bufnr)
end

--- @param uri string
--- @return integer bufnr
function M.to_bufnr(uri)
    local u = get_vim_uri()
    if u and u.to_buf then
        return u.to_buf(uri)
    end
    --- @diagnostic disable-next-line: deprecated
    return vim.uri_to_bufnr(uri)
end

return M
