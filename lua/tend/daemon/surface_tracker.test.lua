local assert = require("tests.helpers.assert")

describe("tend.daemon.surface_tracker", function()
    local Mod = require("tend.daemon.surface_tracker")

    local function new()
        return Mod.SurfaceTracker.new("nvim-1")
    end

    it("starts with no external owners", function()
        assert.is_false(new():has_external_owner("approvals"))
    end)

    it("tracks another client's surface from a surfaces map", function()
        local t = new()
        assert.is_true(t:apply({ surfaces = { approvals = { "kitty-1" } } }))
        assert.is_true(t:has_external_owner("approvals"))
        assert.is_false(t:has_external_owner("statusbar"))
    end)

    it("excludes its own client id", function()
        local t = new()
        t:apply({ surfaces = { approvals = { "nvim-1" } } })
        assert.is_false(t:has_external_owner("approvals"))
        t:apply({ surfaces = { approvals = { "nvim-1", "kitty-1" } } })
        assert.is_true(t:has_external_owner("approvals"))
    end)

    it("supports the clients list shape (id and client_id)", function()
        local t = new()
        t:apply({
            clients = {
                { id = "kitty-1", surfaces = { "approvals" } },
                { client_id = "kitty-2", surfaces = { "hud" } },
            },
        })
        assert.is_true(t:has_external_owner("approvals"))
        assert.is_true(t:has_external_owner("hud"))
    end)

    it("accepts active_surfaces (register result)", function()
        local t = new()
        t:apply({ active_surfaces = { approvals = { "kitty-1" } } })
        assert.is_true(t:has_external_owner("approvals"))
    end)

    it("each snapshot replaces the previous one", function()
        local t = new()
        t:apply({ surfaces = { approvals = { "kitty-1" } } })
        assert.is_true(t:apply({ surfaces = { approvals = {} } }))
        assert.is_false(t:has_external_owner("approvals"))
        assert.is_false(t:apply({ surfaces = {} }))
    end)

    it("ignores payloads without surface info", function()
        local t = new()
        t:apply({ surfaces = { approvals = { "kitty-1" } } })
        assert.is_false(t:apply({}))
        assert.is_false(t:apply(nil))
        assert.is_false(t:apply("x"))
        assert.is_true(t:has_external_owner("approvals"))
    end)

    it("ignores malformed ids", function()
        local t = new()
        t:apply({ surfaces = { approvals = { 5, "", {} } } })
        assert.is_false(t:has_external_owner("approvals"))
    end)

    it("reset clears ownership", function()
        local t = new()
        t:apply({ surfaces = { approvals = { "kitty-1" } } })
        t:reset()
        assert.is_false(t:has_external_owner("approvals"))
    end)

    it("resolve_mode validates auto|never", function()
        assert.same({ "auto", true }, { Mod.resolve_mode("auto") })
        assert.same({ "never", true }, { Mod.resolve_mode("never") })
        assert.same({ "auto", false }, { Mod.resolve_mode("always") })
        assert.same({ "auto", true }, { Mod.resolve_mode(nil) })
    end)
end)
