local assert = require("tests.helpers.assert")
local Child = require("tests.helpers.child")
local Versions = require("tend.daemon.versions")

-- Headless smoke test of the real plugin against a fake daemon: a scripted
-- JSON-RPC server on a real Unix socket inside the child Neovim, so the
-- genuine libuv connect path, command surface, transcript, approval float,
-- and reconnect logic run together with no injected transports. The parent
-- only orchestrates and polls; every poll round-trip lets the child's event
-- loop service socket I/O and timers.
describe("daemon smoke", function()
    local child = Child.new()

    before_each(function()
        child.setup()
        child.lua([[
            _G.daemon = require("tests.helpers.fake_daemon").start()

            -- Scripted UI: selections take the first item, inputs return
            -- whatever the test put in _G.ui_input.
            vim.ui.select = function(items, _, on_choice)
                on_choice(items[1], 1)
            end
            vim.ui.input = function(_, on_confirm)
                on_confirm(_G.ui_input)
            end

            require("tend").setup({
                daemon = {
                    socket = _G.daemon.path,
                    providers = { "codex" },
                },
            })
            _G.ctx = require("tend.commands").current()
            -- This smoke test exercises the real socket/daemon path, not the
            -- chat window machinery; inject a fake widget (real scratch chat
            -- buffers, stubbed windows) so transcript assertions hold without
            -- opening real widget windows headlessly.
            _G.widget = nil
            _G.ctx.widget_factory = function(on_submit)
                local w = {
                    on_submit = on_submit,
                    win_nrs = {},
                    buf_nrs = {
                        chat = -1,
                        todos = vim.api.nvim_create_buf(false, true),
                        files = vim.api.nvim_create_buf(false, true),
                        code = vim.api.nvim_create_buf(false, true),
                        diagnostics = vim.api.nvim_create_buf(false, true),
                    },
                }
                function w:create_chat_buffer()
                    return vim.api.nvim_create_buf(false, true)
                end
                function w:show() end
                function w:hide() end
                function w:destroy() end
                function w:render_header() end
                function w:close_optional_window() end
                _G.widget = w
                return w
            end
            -- A second of real reconnect delay is daemon-outage UX, not test
            -- pace; tighten it so the reconnect scenario observes quickly.
            _G.ctx.conn.reconnect_delay_ms = 100
        ]])
    end)

    after_each(function()
        pcall(child.lua, [[_G.daemon:stop()]])
        child.stop()
    end)

    --- Poll a boolean child expression until true or the tries run out.
    --- @param expr string
    --- @param tries integer|nil
    --- @return boolean
    local function wait_for(expr, tries)
        for _ = 1, tries or 150 do
            if child.lua_get(expr) == true then
                return true
            end
            vim.uv.sleep(20)
        end
        return false
    end

    --- :TendConnect and wait until the workspace is resolved.
    local function attach()
        child.cmd("TendConnect")
        assert.is_true(wait_for("_G.ctx.workspace ~= nil"))
    end

    --- Start a task-less session (provider picked = the first, codex) and send
    --- it the given prompt turn via the chat input (the widget's submit
    --- callback).
    --- @param instruction string
    local function start_session(instruction)
        child.cmd("TendSessionNew")
        assert.is_true(wait_for("_G.ctx:active_session() ~= nil"))
        child.lua(string.format([[_G.widget.on_submit(%q)]], instruction))
    end

    --- @param expr string an expression yielding a params table in the child
    --- @return table
    local function params(expr)
        return child.lua_get(expr)
    end

    it("attach handshakes, registers, and opens the cwd workspace", function()
        attach()

        local hello = params("_G.daemon:calls_for('daemon.hello')[1]")
        assert.same(Versions.REQUIRED, hello.required)

        local register = params("_G.daemon:calls_for('client.register')[1]")
        assert.equal("editor", register.role)
        assert.is_true(register.prompt_capable)
        assert.is_not_nil(register.client_id)

        local open = params("_G.daemon:calls_for('workspace.open')[1]")
        assert.equal(child.lua_get("vim.fn.getcwd()"), open.dir)
        assert.equal("ws-1", child.lua_get("_G.ctx.workspace.workspace_id"))
        assert.equal("connected", child.lua_get("_G.ctx.conn:info().status"))
    end)

    it("a session runs a turn and streams it into the transcript", function()
        attach()
        start_session("do it")

        local start = params("_G.daemon:calls_for('agent.start')[1]")
        assert.equal("codex", start.provider_id)
        assert.equal("ws-1", start.workspace_id)
        -- A task-less session: no task is sent on start.
        assert.is_nil(start.task)
        assert.equal(child.lua_get("vim.fn.getcwd()"), start.worktree_root)

        -- Attach subscribes the repo-wide workspace stream (the approval
        -- channel) first; starting the session subscribes its stream next.
        local subscribes = params("_G.daemon:calls_for('events.subscribe')")
        assert.equal("workspace:ws-1", subscribes[1].stream_id)
        assert.equal("str-ses-1", subscribes[2].stream_id)

        local prompt = params("_G.daemon:calls_for('agent.prompt')[1]")
        assert.equal("ses-1", prompt.session_id)
        assert.equal("do it", prompt.text)

        child.lua([[
            _G.daemon:push_event({
                stream_id = "str-ses-1",
                seq = 1,
                cursor_seq = 1,
                kind = "event",
                type = "agent_message_chunk",
                payload = { text = "hello from agent" },
            })
        ]])
        assert.is_true(wait_for([[vim.tbl_contains(
                vim.api.nvim_buf_get_lines(_G.ctx:active_session().bufnr, 0, -1, false),
                "hello from agent"
            )]]))
    end)

    it("an agent plan renders into the todos panel", function()
        attach()
        start_session("plan it")

        child.lua([[
            _G.daemon:push_event({
                stream_id = "str-ses-1",
                seq = 1,
                cursor_seq = 1,
                kind = "event",
                type = "agent_plan",
                payload = { entries = {
                    { content = "first step", status = "in_progress" },
                    { content = "second step", status = "pending" },
                } },
            })
        ]])
        assert.is_true(wait_for([[vim.tbl_contains(
                vim.api.nvim_buf_get_lines(_G.widget.buf_nrs.todos, 0, -1, false),
                "- [~] first step"
            )]]))
    end)

    it("attached file context reaches agent.prompt as content", function()
        attach()
        start_session("hi")

        child.lua([[
            _G.ctx:add_files({ "lua/tend/init.lua" })
            _G.widget.on_submit("look at this")
        ]])
        assert.is_true(wait_for("#_G.daemon:calls_for('agent.prompt') >= 2"))
        -- The turn carrying context is the latest prompt.
        local prompts = params("_G.daemon:calls_for('agent.prompt')")
        local last = prompts[#prompts]
        assert.equal("look at this", last.content[1].text)
        assert.equal("resource_link", last.content[2].type)
        assert.is_not_nil(
            tostring(last.content[2].uri):find("init.lua", 1, true)
        )
    end)

    it("a '/command' submission invokes it on the daemon", function()
        attach()
        start_session("hi")
        -- Starting the session primes its command set.
        assert.is_true(wait_for("#_G.daemon:calls_for('slash.list') >= 1"))

        child.lua([[_G.widget.on_submit("/tasks now")]])
        assert.is_true(wait_for("#_G.daemon:calls_for('slash.invoke') == 1"))
        local invoke = params("_G.daemon:calls_for('slash.invoke')[1]")
        assert.equal("ses-1", invoke.session_id)
        assert.equal("tasks", invoke.command)
        assert.equal("now", invoke.args)
    end)

    it("an approval prompt round-trips through the float", function()
        attach()

        -- The daemon announces the approval on the workspace stream; the
        -- plugin pulls its display from approval.list.
        child.lua([[
            _G.daemon.responses["approval.list"] = function()
                return { approvals = { {
                    approval_id = "ap-1",
                    session_id = "ses-1",
                    kind = "pane_run",
                    display = {
                        title = "Run: make",
                        subtitle = "session ses-1 · pane run · /repo",
                        command = "make",
                        choices = {
                            { kind = "allow_once", label = "Approve" },
                            { kind = "reject_once", label = "Deny" },
                        },
                    },
                } } }
            end
            _G.daemon:push_event({
                stream_id = "workspace:ws-1",
                seq = 1,
                cursor_seq = 1,
                kind = "event",
                type = "approval_requested",
                payload = { session_id = "ses-1", approval_id = "ap-1", kind = "pane_run" },
            })
        ]])
        assert.is_true(wait_for("_G.ctx.conn.approvals.view:is_open() == true"))
        local lines = child.lua_get(
            "vim.api.nvim_buf_get_lines("
                .. "_G.ctx.conn.approvals.view:bufnr(), 0, -1, false)"
        )
        assert.is_true(vim.tbl_contains(lines, "$ make"))

        child.type_keys("a")
        assert.is_true(
            wait_for("#_G.daemon:calls_for('approval.respond') == 1")
        )
        local respond = params("_G.daemon:calls_for('approval.respond')[1]")
        assert.equal("ap-1", respond.approval_id)
        assert.is_true(respond.approved)
        -- The ack alone keeps the approval (marked sent); it leaves, and the
        -- float closes, only on approval_resolved (G-0015 R1).
        assert.is_true(wait_for([[vim.tbl_contains(
                vim.api.nvim_buf_get_lines(_G.ctx.conn.approvals.view:bufnr(), 0, -1, false),
                "✓ approved — waiting for the daemon"
            )]]))
        child.lua([[
            _G.daemon:push_event({
                stream_id = "workspace:ws-1",
                seq = 2,
                cursor_seq = 2,
                kind = "event",
                type = "approval_resolved",
                payload = { session_id = "ses-1", approval_id = "ap-1", approved = true },
            })
        ]])
        assert.is_true(
            wait_for("_G.ctx.conn.approvals.view:is_open() == false")
        )
    end)

    it("reconnects after a drop and keeps streaming events", function()
        attach()
        start_session("go")
        child.lua([[
            _G.daemon:push_event({
                stream_id = "str-ses-1",
                seq = 1,
                cursor_seq = 1,
                kind = "event",
                type = "agent_message_chunk",
                payload = { text = "before the drop" },
            })
        ]])
        assert.is_true(wait_for([[table.concat(
                vim.api.nvim_buf_get_lines(_G.ctx:active_session().bufnr, 0, -1, false),
                "\n"
            ):find("before the drop", 1, true) ~= nil]]))

        child.lua([[_G.daemon:drop()]])
        -- The same identity re-registers and every tracked stream is
        -- re-subscribed from its cursor. Two streams are tracked (the workspace
        -- approval channel + the session), so the initial two subscribes become
        -- four after the reconnect bootstrap.
        assert.is_true(wait_for("#_G.daemon:calls_for('client.register') == 2"))
        assert.is_true(
            wait_for("#_G.daemon:calls_for('events.subscribe') == 4")
        )
        local registers = params("_G.daemon:calls_for('client.register')")
        assert.equal(registers[1].client_id, registers[2].client_id)
        -- The session stream is re-subscribed from its cursor (last_seq 1). The
        -- bootstrap re-subscribes tracked streams in unspecified order, so scan
        -- the post-reconnect calls (3..) for the session one.
        local resubscribe = params([[(function()
            local subs = _G.daemon:calls_for('events.subscribe')
            for i = 3, #subs do
                if subs[i].stream_id == "str-ses-1" then
                    return subs[i]
                end
            end
        end)()]])
        assert.equal("str-ses-1", resubscribe.stream_id)
        assert.equal(1, resubscribe.last_seq)

        child.lua([[
            _G.daemon:push_event({
                stream_id = "str-ses-1",
                seq = 2,
                cursor_seq = 2,
                kind = "event",
                type = "agent_message_chunk",
                payload = { text = "after the drop" },
            })
        ]])
        assert.is_true(wait_for([[table.concat(
                vim.api.nvim_buf_get_lines(_G.ctx:active_session().bufnr, 0, -1, false),
                "\n"
            ):find("after the drop", 1, true) ~= nil]]))
    end)
end)
