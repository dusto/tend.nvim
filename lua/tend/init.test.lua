local assert = require("tests.helpers.assert")

describe("tend init", function()
    local Tend = require("tend")

    describe("setup ui validation", function()
        local Config = require("tend.config")
        local Logger = require("tend.utils.logger")
        local spy = require("tests.helpers.spy")
        local saved_ui

        before_each(function()
            saved_ui = vim.deepcopy(Config.ui)
        end)

        after_each(function()
            Config.ui = saved_ui
        end)

        it("restores ui defaults when ui is not a table", function()
            local notify = spy.stub(Logger, "notify")
            local bogus = vim.json.decode('"bogus"')
            Config.ui = bogus
            -- merge sees no user ui, so the bad value reaches the check.
            local ok = pcall(Tend.setup, {})
            notify:revert()
            assert.is_true(ok)
            assert.equal("table", type(Config.ui))
            assert.equal("auto", Config.ui.external_surfaces)
            assert.is_true(notify.call_count >= 1)
        end)
    end)

    describe("_set_plug_mappings", function()
        --- A mapping exists when maparg (dict form, so function rhs is reported)
        --- returns a non-empty table.
        --- @param lhs string
        --- @param mode string
        --- @return boolean
        local function mapped(lhs, mode)
            local m = vim.fn.maparg(lhs, mode, false, true)
            return type(m) == "table" and not vim.tbl_isempty(m)
        end

        it("defines the context-action <Plug> targets", function()
            --- @diagnostic disable-next-line: invisible
            Tend._set_plug_mappings()
            assert.is_true(mapped("<Plug>(tend-add-selection)", "x"))
            assert.is_true(mapped("<Plug>(tend-add-file)", "n"))
            assert.is_true(mapped("<Plug>(tend-add-line-diagnostics)", "n"))
            assert.is_true(mapped("<Plug>(tend-add-buffer-diagnostics)", "n"))
            assert.is_true(mapped("<Plug>(tend-stop)", "n"))
        end)
    end)
end)
