local assert = require("tests.helpers.assert")

describe("tend.theme", function()
    local Theme = require("tend.theme")

    describe("get_language_from_path", function()
        it("maps .md to 'markdown' (tree-sitter has no 'md' alias)", function()
            assert.equal("markdown", Theme.get_language_from_path("README.md"))
        end)

        it("returns extension as-is when not in lang_map", function()
            assert.equal("lua", Theme.get_language_from_path("init.lua"))
        end)

        it("applies lang_map aliases", function()
            assert.equal("python", Theme.get_language_from_path("a.py"))
            assert.equal("bash", Theme.get_language_from_path("a.sh"))
        end)

        it("returns empty string for path without extension", function()
            assert.equal("", Theme.get_language_from_path("Makefile"))
        end)
    end)

    describe("collab highlight groups", function()
        it("defines the collab overlay groups on setup", function()
            local names = {
                Theme.HL_GROUPS.COLLAB_WORKING,
                Theme.HL_GROUPS.COLLAB_STAGED,
                Theme.HL_GROUPS.COLLAB_DIRECT,
                Theme.HL_GROUPS.COLLAB_COMMENT,
                Theme.HL_GROUPS.COLLAB_SIGN,
            }
            assert.same({
                "TendCollabWorking",
                "TendCollabStaged",
                "TendCollabDirect",
                "TendCollabComment",
                "TendCollabSign",
            }, names)
            Theme.setup()
            for _, name in ipairs(names) do
                assert.is_true(
                    vim.tbl_count(vim.api.nvim_get_hl(0, { name = name })) > 0
                )
            end
        end)
    end)
end)
