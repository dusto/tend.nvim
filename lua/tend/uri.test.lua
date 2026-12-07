local assert = require("tests.helpers.assert")

describe("tend.uri", function()
    local Uri = require("tend.uri")
    local original

    before_each(function()
        original = rawget(vim, "uri")
    end)

    after_each(function()
        rawset(vim, "uri", original)
    end)

    it("round-trips fname <-> uri on the current Neovim", function()
        local path = vim.fn.tempname() .. "/a b.txt"
        local uri = Uri.from_fname(path)
        assert.truthy(uri:match("^file://"))
        assert.equal(
            vim.fs.normalize(path),
            vim.fs.normalize(Uri.to_fname(uri))
        )
    end)

    it("round-trips bufnr <-> uri on the current Neovim", function()
        local path = vim.fn.tempname() .. ".txt"
        local bufnr = vim.fn.bufadd(path)
        local uri = Uri.from_bufnr(bufnr)
        assert.truthy(uri:match("^file://"))
        assert.equal(bufnr, Uri.to_bufnr(uri))
        vim.api.nvim_buf_delete(bufnr, { force = true })
    end)

    it("uses vim.uri.* when present", function()
        local calls = {}
        rawset(vim, "uri", {
            from_fname = function(p)
                calls[#calls + 1] = { "from_fname", p }
                return "ff"
            end,
            to_fname = function(u)
                calls[#calls + 1] = { "to_fname", u }
                return "tf"
            end,
            from_buf = function(b)
                calls[#calls + 1] = { "from_buf", b }
                return "fb"
            end,
            to_buf = function(u)
                calls[#calls + 1] = { "to_buf", u }
                return 42
            end,
        })
        assert.equal("ff", Uri.from_fname("/x"))
        assert.equal("tf", Uri.to_fname("file:///x"))
        assert.equal("fb", Uri.from_bufnr(7))
        assert.equal(42, Uri.to_bufnr("file:///y"))
        assert.same({
            { "from_fname", "/x" },
            { "to_fname", "file:///x" },
            { "from_buf", 7 },
            { "to_buf", "file:///y" },
        }, calls)
    end)

    it(
        "falls back to legacy vim.uri_* when vim.uri lacks a function",
        function()
            rawset(vim, "uri", {})
            local path = vim.fn.tempname()
            assert.truthy(Uri.from_fname(path):match("^file://"))
        end
    )
end)
