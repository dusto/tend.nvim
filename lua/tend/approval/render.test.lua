local assert = require("tests.helpers.assert")

describe("tend.approval.render", function()
    local Render = require("tend.approval.render")

    -- The shared golden approval.list fixtures, vendored from
    -- tend/testdata/approval-fixtures (G-0013 R4).
    local fixture_dir = "tests/fixtures/approval-fixtures"

    --- @return table<string, table> name -> approval.list summary
    local function fixtures()
        local out = {}
        for name, kind in vim.fs.dir(fixture_dir) do
            if kind == "file" and name:match("%.json$") then
                local text = table.concat(
                    vim.fn.readfile(fixture_dir .. "/" .. name),
                    "\n"
                )
                out[name] = vim.json.decode(text).approvals[1]
            end
        end
        return out
    end

    it("finds the golden fixture set", function()
        assert.is_true(vim.tbl_count(fixtures()) >= 10)
    end)

    it("renders every populated display field of every fixture", function()
        for name, summary in pairs(fixtures()) do
            local lines = Render.render({
                approval_id = summary.approval_id,
                session_id = summary.session_id,
                kind = summary.kind,
                display = summary.display,
            })
            local text = table.concat(lines, "\n")
            local d = summary.display
            local want = { d.title, d.subtitle, d.context }
            for _, risk in ipairs(d.risk or {}) do
                table.insert(want, "⚠ " .. risk)
            end
            for _, line in ipairs(d.body or {}) do
                table.insert(want, line)
            end
            if d.command then
                table.insert(want, "$ " .. d.command)
            end
            for _, line in
                ipairs(vim.split(d.diff or "", "\n", { plain = true }))
            do
                table.insert(want, line)
            end
            for _, w in ipairs(want) do
                if w and w ~= "" and not text:find(w, 1, true) then
                    error(name .. " is missing " .. vim.inspect(w))
                end
            end
            -- Detail is never rendered (G-0013 R2).
            assert.is_nil(text:find("tool_call_id", 1, true))
        end
    end)

    it("highlights the title, risk, and diff lines", function()
        local lines, marks = Render.render({
            approval_id = "ap-1",
            session_id = "ses-1",
            kind = "agent_tool",
            display = {
                title = "Write src/foo.go",
                risk = { "outside the worktree" },
                diff = "--- a/src/foo.go\n+++ b/src/foo.go\n@@ -1 +1 @@\n-old\n+new",
            },
        })
        local by_row = {}
        for _, m in ipairs(marks) do
            by_row[lines[m.row + 1]] = m.group
        end
        assert.equal("Title", by_row["Write src/foo.go"])
        assert.equal("WarningMsg", by_row["⚠ outside the worktree"])
        assert.equal("Changed", by_row["@@ -1 +1 @@"])
        assert.equal("Removed", by_row["-old"])
        assert.equal("Added", by_row["+new"])
    end)

    it("shows a pinned respond failure, and a sent decision", function()
        local failed = Render.render({
            approval_id = "ap-8",
            session_id = "ses-1",
            kind = "pane_open",
            display = { title = "Open a terminal pane" },
            error = "respond failed: stale",
        })
        assert.equal("✗ respond failed: stale (any key dismisses)", failed[2])
        local sent = Render.render({
            approval_id = "ap-8",
            session_id = "ses-1",
            kind = "pane_open",
            display = { title = "Open a terminal pane" },
            sent = true,
        })
        assert.equal("✓ approved — waiting for the daemon", sent[2])
    end)
end)
