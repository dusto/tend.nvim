local assert = require("tests.helpers.assert")
local spy = require("tests.helpers.spy")

-- The manager drives buffers, extmarks, and keymaps directly and talks to the
-- daemon only through injected deps, so it runs in-process against a scripted
-- request function whose replies are synchronous.
describe("tend.collab.manager", function()
    local ManagerMod = require("tend.collab.manager")
    local AnchorStoreMod = require("tend.daemon.anchor_store")
    local OverlayMod = require("tend.collab.overlay")
    local Logger = require("tend.utils.logger")
    local Uri = require("tend.uri")

    local DOC = {
        "# Spec", -- 0
        "lead", -- 1
        "<!-- @tend id=sec-auth role=security provider=agy -->", -- 2
        "> Threat-model login.", -- 3
        "<!-- @tend:content id=sec-auth -->", -- 4
        "existing", -- 5
        "<!-- @tend:end id=sec-auth -->", -- 6
        "## Alternatives", -- 7
        "<!-- @tend role=architect Compare approaches -->", -- 8
        "Option A", -- 9
    }

    --- @type { method: string, params: table }[]
    local calls
    --- @type table<string, table|fun(params: table, cb: fun(err: table|nil, result: any)|nil): table|nil>
    local replies
    --- @type (fun(provider: string, cb: fun(session_id: string|nil), ws: tend.collab.WorkspaceRef|nil))|nil
    local on_start_session
    --- @type tend.rpc.TrackedStream[]
    local tracked
    --- @type string[]
    local untracked
    --- @type string[]
    local started
    --- @type { change_set_id: string, files: tend.ui.DiffReview.File[] }[]
    local diffs
    --- @type { msg: string, level: integer|nil }[]
    local notices
    --- @type tend.daemon.AnchorStore
    local anchors
    --- @type tend.collab.Manager
    local manager
    --- @type table|nil
    local workspace
    --- @type string|nil
    local default_provider
    --- @type integer[]
    local buffers
    --- @type string[]
    local tempfiles
    --- @type TestStub[]
    local stubs
    --- @type integer
    local prev_buf

    --- @param lines string[]|nil
    --- @return integer bufnr
    --- @return string uri
    local function make_doc(lines)
        local path = vim.fn.tempname() .. ".md"
        table.insert(tempfiles, path)
        local bufnr = vim.fn.bufadd(path)
        vim.fn.bufload(bufnr)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines or DOC)
        table.insert(buffers, bufnr)
        return bufnr, Uri.from_bufnr(bufnr)
    end

    --- @param method string
    --- @return { method: string, params: table }[]
    local function calls_of(method)
        return vim.tbl_filter(function(c)
            return c.method == method
        end, calls)
    end

    --- @param bufnr integer
    --- @param ns integer
    --- @return vim.api.keyset.get_extmark_item[]
    local function marks(bufnr, ns)
        return vim.api.nvim_buf_get_extmarks(
            bufnr,
            ns,
            0,
            -1,
            { details = true }
        )
    end

    --- Status banners (virt_lines marks; the mode header is virt_text only).
    --- @param bufnr integer
    --- @return vim.api.keyset.get_extmark_item[]
    local function banners(bufnr)
        return vim.tbl_filter(function(m)
            return m[4].virt_lines ~= nil
        end, marks(bufnr, OverlayMod.NS_STATUS))
    end

    --- Show bufnr in the current window with the cursor on 0-indexed row.
    --- @param bufnr integer
    --- @param row integer
    local function cursor_at(bufnr, row)
        vim.api.nvim_win_set_buf(0, bufnr)
        vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
    end

    --- Deliver a doc-stream event to the tracked stream's handler.
    --- @param type string
    --- @param payload table
    local function push(type, payload)
        tracked[#tracked].on_event(
            { type = type, payload = payload },
            { replayed = false }
        )
    end

    --- @param overrides table|nil
    --- @return tend.collab.Proposal
    local function proposal(overrides)
        --- @type tend.collab.Proposal
        local p = {
            proposal_id = "p1",
            section_id = "sec-auth",
            session_id = "s1",
            new_text = "rewritten",
            diff = "-existing\n+rewritten",
            summary = "tighten",
            status = "pending",
        }
        return vim.tbl_extend("force", p, overrides or {}) --[[@as tend.collab.Proposal]]
    end

    before_each(function()
        calls, tracked, untracked, started, diffs, notices =
            {}, {}, {}, {}, {}, {}
        buffers, tempfiles, stubs = {}, {}, {}
        prev_buf = vim.api.nvim_get_current_buf()
        workspace = { workspace_id = "ws1", worktree_root = "/repo" }
        default_provider = "claude"
        on_start_session = nil
        replies = {
            ["collab.open"] = function(params)
                return {
                    result = {
                        uri = params.uri,
                        stream_id = "doc:ws1:abc",
                        apply_mode = params.apply_mode,
                        trigger_mode = params.trigger_mode,
                        anchors = params.anchors,
                        proposals = {},
                        comments = {},
                    },
                }
            end,
            ["collab.sync_anchors"] = function(params)
                return { result = { anchors = params.anchors } }
            end,
            ["collab.set_mode"] = { result = {} },
            ["collab.close"] = { result = { closed = true } },
            ["collab.resolve_proposal"] = { result = { applied = true } },
            ["agent.prompt"] = { result = { status = "ok" } },
        }
        local notify = spy.stub(Logger, "notify")
        notify:invokes(function(msg, level)
            table.insert(notices, { msg = msg, level = level })
        end)
        table.insert(stubs, notify)
        anchors = AnchorStoreMod.AnchorStore.new()
        manager = ManagerMod.Manager.new({
            request = function(method, params, cb)
                table.insert(calls, { method = method, params = params })
                local reply = replies[method]
                if type(reply) == "function" then
                    reply = reply(params, cb)
                end
                if reply and cb then
                    cb(reply.err, reply.result)
                end
            end,
            subscriber = {
                track = function(_, spec)
                    table.insert(tracked, spec)
                end,
                untrack = function(_, stream_id)
                    table.insert(untracked, stream_id)
                end,
            },
            anchors = anchors,
            workspace = function()
                return workspace
            end,
            start_session = function(provider, cb, ws)
                table.insert(started, provider)
                if on_start_session then
                    on_start_session(provider, cb, ws)
                    return
                end
                cb("session-" .. #started)
            end,
            default_provider = function()
                return default_provider
            end,
            show_diff = function(change_set_id, files)
                table.insert(
                    diffs,
                    { change_set_id = change_set_id, files = files }
                )
            end,
            config = vim.deepcopy(require("tend.config_default").collab),
            sync_delay_ms = 10000,
        })
    end)

    after_each(function()
        manager:dispose()
        for _, s in ipairs(stubs) do
            s:revert()
        end
        if vim.api.nvim_buf_is_valid(prev_buf) then
            vim.api.nvim_win_set_buf(0, prev_buf)
        end
        for _, b in ipairs(buffers) do
            if vim.api.nvim_buf_is_valid(b) then
                vim.api.nvim_buf_delete(b, { force = true })
            end
        end
        for _, p in ipairs(tempfiles) do
            os.remove(p)
        end
    end)

    describe("open", function()
        it(
            "anchors every section and opens the document on the daemon",
            function()
                local bufnr, uri = make_doc()
                manager:open(bufnr)
                assert.is_true(manager:is_open(bufnr))
                assert.same(
                    { "sec-spec", "sec-auth", "sec-alternatives" },
                    vim.tbl_map(function(a)
                        return a.anchor_id
                    end, anchors:list(bufnr))
                )
                local open = calls_of("collab.open")
                assert.equal(1, #open)
                local p = open[1].params
                assert.same({ "ws1", "/repo", uri, "staged", "manual" }, {
                    p.workspace_id,
                    p.worktree_root,
                    p.uri,
                    p.apply_mode,
                    p.trigger_mode,
                })
                assert.same({
                    id = "sec-auth",
                    heading = "Spec",
                    level = 1,
                    start_line = 5,
                    end_line = 6,
                    role = "security",
                    provider = "agy",
                    prompt = "Threat-model login.",
                    prompt_hash = vim.fn.sha256("Threat-model login."),
                    section_hash = vim.fn.sha256("existing"),
                }, p.anchors[2])
                assert.equal(1, #tracked)
                assert.same(
                    { "ws1", "doc:ws1:abc" },
                    { tracked[1].workspace_id, tracked[1].stream_id }
                )
                assert.equal("staged", vim.b[bufnr].tend_collab_mode)
            end
        )

        it("honours an explicit apply mode", function()
            local bufnr = make_doc()
            manager:open(bufnr, { apply_mode = "direct" })
            assert.equal("direct", calls_of("collab.open")[1].params.apply_mode)
        end)

        it("reports and does nothing without a workspace", function()
            workspace = nil
            local bufnr = make_doc()
            manager:open(bufnr)
            assert.is_false(manager:is_open(bufnr))
            assert.equal(0, #calls)
            assert.equal(1, #notices)
        end)

        it("installs the buffer-local collab keymaps", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            cursor_at(bufnr, 0)
            for _, lhs in ipairs({ "ga", "gr", "gd", "]a", "[a" }) do
                assert.equal(1, vim.fn.maparg(lhs, "n", false, true).buffer)
            end
            assert.equal(
                1,
                vim.fn.maparg("<localLeader>td", "x", false, true).buffer
            )
        end)

        it("tears down when the daemon refuses the open", function()
            replies["collab.open"] =
                { err = { code = -32602, message = "bad uri" } }
            local bufnr = make_doc()
            manager:open(bufnr)
            assert.is_false(manager:is_open(bufnr))
            assert.same({}, anchors:list(bufnr))
            cursor_at(bufnr, 0)
            assert.same({}, vim.fn.maparg("ga", "n", false, true))
        end)

        it(
            "renders the daemon snapshot's states and pending proposals",
            function()
                replies["collab.open"] = function(params)
                    local anchors_out = vim.deepcopy(params.anchors)
                    anchors_out[2].state = "working"
                    anchors_out[2].status_message = "drafting"
                    return {
                        result = {
                            stream_id = "doc:ws1:abc",
                            apply_mode = "staged",
                            anchors = anchors_out,
                            proposals = {
                                proposal(),
                                proposal({
                                    proposal_id = "p0",
                                    status = "rejected",
                                }),
                            },
                            comments = {},
                        },
                    }
                end
                local bufnr = make_doc()
                manager:open(bufnr)
                assert.equal(1, #banners(bufnr))
                assert.equal(1, #marks(bufnr, OverlayMod.NS_PROPOSALS))
            end
        )
    end)

    describe("close", function()
        it("closes on the daemon and removes every local trace", function()
            local bufnr, uri = make_doc()
            manager:open(bufnr)
            manager:close(bufnr)
            assert.is_false(manager:is_open(bufnr))
            assert.same({ uri = uri }, calls_of("collab.close")[1].params)
            assert.same({ "doc:ws1:abc" }, untracked)
            assert.same({}, anchors:list(bufnr))
            assert.equal(0, #marks(bufnr, OverlayMod.NS_STATUS))
            assert.is_nil(vim.b[bufnr].tend_collab_mode)
            cursor_at(bufnr, 0)
            assert.same({}, vim.fn.maparg("ga", "n", false, true))
        end)

        it("closes when the buffer is wiped out", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            vim.api.nvim_buf_delete(bufnr, { force = true })
            assert.is_false(manager:is_open(bufnr))
            assert.equal(1, #calls_of("collab.close"))
        end)

        it("keeps other buffers' collab state when one closes", function()
            local a = make_doc()
            local b = make_doc()
            manager:open(a)
            manager:open(b)
            manager:close(a)
            assert.is_false(manager:is_open(a))
            assert.is_true(manager:is_open(b))
            assert.equal(3, #anchors:list(b))
        end)

        it("dispose tears every buffer down without daemon calls", function()
            local a = make_doc()
            manager:open(a)
            manager:dispose()
            assert.is_false(manager:is_open(a))
            assert.equal(0, #calls_of("collab.close"))
            assert.same({}, anchors:list(a))
        end)
    end)

    describe("toggle_mode", function()
        it("cycles staged -> direct and records it on the buffer", function()
            local bufnr, uri = make_doc()
            manager:open(bufnr)
            manager:toggle_mode(bufnr)
            assert.same(
                { uri = uri, apply_mode = "direct" },
                calls_of("collab.set_mode")[1].params
            )
            assert.equal("direct", vim.b[bufnr].tend_collab_mode)
            manager:toggle_mode(bufnr)
            manager:toggle_mode(bufnr)
            assert.equal("staged", vim.b[bufnr].tend_collab_mode)
        end)

        it("sets an explicit mode and rejects an unknown one", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            manager:toggle_mode(bufnr, "gated")
            assert.equal("gated", vim.b[bufnr].tend_collab_mode)
            manager:toggle_mode(bufnr, "bogus")
            assert.equal(1, #calls_of("collab.set_mode"))
            assert.equal("gated", vim.b[bufnr].tend_collab_mode)
        end)
    end)

    describe("doc stream events", function()
        it("renders an agent status banner", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push("collab_agent_status", {
                section_id = "sec-auth",
                state = "working",
                message = "on it",
            })
            local b = banners(bufnr)
            assert.equal(1, #b)
            assert.equal(5, b[1][2])
            assert.equal(
                "󱚠 [security · working] on it",
                b[1][4].virt_lines[1][1][1]
            )
        end)

        it("shows a staged proposal until it is resolved", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push("collab_proposal_created", { proposal = proposal() })
            assert.equal(1, #marks(bufnr, OverlayMod.NS_PROPOSALS))
            push("collab_proposal_resolved", {
                proposal_id = "p1",
                section_id = "sec-auth",
                status = "rejected",
            })
            assert.equal(0, #marks(bufnr, OverlayMod.NS_PROPOSALS))
        end)

        it("renders review comments", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push("collab_comment_added", {
                comment = {
                    comment_id = "c1",
                    section_id = "sec-alternatives",
                    body = "add C",
                },
            })
            local cm = marks(bufnr, OverlayMod.NS_COMMENTS)
            assert.equal(1, #cm)
            assert.equal(9, cm[1][2])
        end)

        it("flashes the section an agent's text landed in", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push(
                "collab_section_applied",
                { section_id = "sec-auth", section_hash = "h" }
            )
            local m = marks(bufnr, OverlayMod.NS_ATTRIBUTION)
            assert.equal(1, #m)
            assert.equal(5, m[1][2])
        end)
    end)

    describe("proposal actions", function()
        it("accepts the proposal of the section under the cursor", function()
            local bufnr, uri = make_doc()
            manager:open(bufnr)
            push("collab_proposal_created", { proposal = proposal() })
            cursor_at(bufnr, 5)
            manager:accept_under_cursor(bufnr)
            assert.same(
                { uri = uri, proposal_id = "p1", action = "accept" },
                calls_of("collab.resolve_proposal")[1].params
            )
            assert.equal(0, #marks(bufnr, OverlayMod.NS_PROPOSALS))
        end)

        it(
            "reports why an accept did not apply and keeps the proposal",
            function()
                replies["collab.resolve_proposal"] = {
                    result = { applied = false, reason = "section changed" },
                }
                local bufnr = make_doc()
                manager:open(bufnr)
                push("collab_proposal_created", { proposal = proposal() })
                cursor_at(bufnr, 2)
                manager:accept_under_cursor(bufnr)
                assert.equal(1, #marks(bufnr, OverlayMod.NS_PROPOSALS))
                assert.truthy(
                    notices[#notices].msg:find("section changed", 1, true)
                )
            end
        )

        it(
            "reports when the cursor's section has no pending proposal",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 9)
                manager:accept_under_cursor(bufnr)
                assert.equal(0, #calls_of("collab.resolve_proposal"))
                assert.equal(1, #notices)
            end
        )

        it("rejects with feedback", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push("collab_proposal_created", { proposal = proposal() })
            cursor_at(bufnr, 5)
            manager:reject_under_cursor(bufnr, "too terse")
            local p = calls_of("collab.resolve_proposal")[1].params
            assert.same(
                { "p1", "reject", "too terse" },
                { p.proposal_id, p.action, p.feedback }
            )
        end)

        it("asks for optional feedback and aborts on cancel", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push("collab_proposal_created", { proposal = proposal() })
            cursor_at(bufnr, 5)
            local input = spy.stub(vim.ui, "input")
            table.insert(stubs, input)
            input:invokes(function(_, on_confirm)
                on_confirm(nil)
            end)
            manager:reject_under_cursor(bufnr)
            assert.equal(0, #calls_of("collab.resolve_proposal"))
            input:invokes(function(_, on_confirm)
                on_confirm("")
            end)
            manager:reject_under_cursor(bufnr)
            local p = calls_of("collab.resolve_proposal")[1].params
            assert.same({ "reject", nil }, { p.action, p.feedback })
        end)

        it("diffs the live section against the proposal", function()
            local bufnr, uri = make_doc()
            manager:open(bufnr)
            push("collab_proposal_created", { proposal = proposal() })
            cursor_at(bufnr, 5)
            manager:diff_under_cursor(bufnr)
            assert.same({
                change_set_id = "collab-p1",
                files = {
                    { uri = uri, before = "existing", after = "rewritten" },
                },
            }, diffs[1])
        end)
    end)

    describe("jumps", function()
        it("moves between sections needing attention, wrapping", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            push("collab_proposal_created", { proposal = proposal() })
            push("collab_comment_added", {
                comment = {
                    comment_id = "c1",
                    section_id = "sec-alternatives",
                    body = "x",
                },
            })
            cursor_at(bufnr, 0)
            manager:jump_next(bufnr)
            assert.equal(3, vim.api.nvim_win_get_cursor(0)[1])
            manager:jump_next(bufnr)
            assert.equal(8, vim.api.nvim_win_get_cursor(0)[1])
            manager:jump_next(bufnr)
            assert.equal(3, vim.api.nvim_win_get_cursor(0)[1])
            manager:jump_prev(bufnr)
            assert.equal(8, vim.api.nvim_win_get_cursor(0)[1])
        end)

        it("falls back to every section when none needs attention", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            cursor_at(bufnr, 0)
            manager:jump_next(bufnr)
            assert.equal(3, vim.api.nvim_win_get_cursor(0)[1])
        end)
    end)

    describe("sync", function()
        it("re-anchors a new heading and syncs the daemon", function()
            local bufnr, uri = make_doc()
            manager:open(bufnr)
            vim.api.nvim_buf_set_lines(
                bufnr,
                -1,
                -1,
                false,
                { "## Risks", "none yet" }
            )
            manager:sync(bufnr)
            local sync = calls_of("collab.sync_anchors")
            assert.equal(1, #sync)
            assert.equal(uri, sync[1].params.uri)
            assert.equal("sec-risks", sync[1].params.anchors[4].id)
            local risks = anchors:get(bufnr, "sec-risks")
            --- @cast risks -nil
            assert.equal("none yet", risks.content)
        end)

        it("skips the daemon when the geometry did not change", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            manager:sync(bufnr)
            assert.equal(0, #calls_of("collab.sync_anchors"))
        end)

        it("drops anchors for removed sections", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            vim.api.nvim_buf_set_lines(bufnr, 7, 10, false, {})
            manager:sync(bufnr)
            assert.is_nil(anchors:get(bufnr, "sec-alternatives"))
        end)
    end)

    describe("delegate", function()
        it("wraps a line range in a fenced directive and syncs", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            manager:delegate(bufnr, {
                line1 = 2,
                line2 = 2,
                role = "editor",
                prompt = "Expand the lead",
            })
            local lines = vim.api.nvim_buf_get_lines(bufnr, 1, 6, false)
            assert.same({
                "<!-- @tend id=sec-editor role=editor provider=claude -->",
                "> Expand the lead",
                "<!-- @tend:content id=sec-editor -->",
                "lead",
                "<!-- @tend:end id=sec-editor -->",
            }, lines)
            local sync = calls_of("collab.sync_anchors")
            assert.equal(1, #sync)
            assert.is_not_nil(anchors:get(bufnr, "sec-editor"))
        end)

        it(
            "inserts an empty block below the cursor, asking for the directive",
            function()
                local bufnr = make_doc()
                cursor_at(bufnr, 1)
                local input = spy.stub(vim.ui, "input")
                table.insert(stubs, input)
                local answers = { "reviewer", "Check facts" }
                input:invokes(function(_, on_confirm)
                    on_confirm(table.remove(answers, 1))
                end)
                manager:delegate(bufnr, {})
                assert.same({
                    "<!-- @tend id=sec-reviewer role=reviewer provider=claude -->",
                    "> Check facts",
                    "<!-- @tend:content id=sec-reviewer -->",
                    "<!-- @tend:end id=sec-reviewer -->",
                }, vim.api.nvim_buf_get_lines(
                    bufnr,
                    2,
                    6,
                    false
                ))
                -- Collab is off on this buffer: authoring works, nothing is synced.
                assert.equal(0, #calls)
            end
        )

        it("makes the directive id unique", function()
            local bufnr = make_doc()
            manager:delegate(
                bufnr,
                { line1 = 2, line2 = 2, role = "security", prompt = "x" }
            )
            assert.equal(
                "<!-- @tend id=sec-security role=security provider=claude -->",
                vim.api.nvim_buf_get_lines(bufnr, 1, 2, false)[1]
            )
            manager:delegate(
                bufnr,
                { line1 = 1, line2 = 1, role = "security", prompt = "y" }
            )
            assert.equal(
                "<!-- @tend id=sec-security-2 role=security provider=claude -->",
                vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1]
            )
        end)
    end)

    describe("run_directive", function()
        it(
            "starts a session for the directive's provider and prompts it",
            function()
                local bufnr, uri = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                manager:run_directive(bufnr)
                assert.same({ "agy" }, started)
                local prompts = calls_of("agent.prompt")
                assert.equal(1, #prompts)
                assert.equal("session-1", prompts[1].params.session_id)
                local text = prompts[1].params.text
                assert.truthy(text:find(uri, 1, true))
                assert.truthy(text:find('"sec-auth"', 1, true))
                assert.truthy(text:find("doc_write_section", 1, true))
                assert.truthy(text:find("Threat-model login.", 1, true))
            end
        )

        it(
            "does not re-dispatch an unchanged directive unless forced",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                manager:run_directive(bufnr)
                manager:run_directive(bufnr)
                assert.equal(1, #calls_of("agent.prompt"))
                manager:run_directive(bufnr, false, true)
                assert.equal(2, #calls_of("agent.prompt"))
                -- The directive's session is reused.
                assert.same({ "agy" }, started)
            end
        )

        it("dispatches only changed directives on run-all", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            manager:run_directive(bufnr, true)
            assert.same({ "agy", "claude" }, started)
            assert.equal(2, #calls_of("agent.prompt"))
            vim.api.nvim_buf_set_lines(bufnr, 8, 9, false, {
                "<!-- @tend role=architect Compare three approaches -->",
            })
            manager:run_directive(bufnr, true)
            local prompts = calls_of("agent.prompt")
            assert.equal(3, #prompts)
            assert.equal("session-2", prompts[3].params.session_id)
        end)

        it("reports when no provider can be resolved", function()
            default_provider = nil
            local bufnr = make_doc()
            manager:open(bufnr)
            cursor_at(bufnr, 9)
            manager:run_directive(bufnr)
            assert.same({}, started)
            assert.truthy(notices[#notices].msg:find("provider", 1, true))
        end)

        it("reports when the cursor is not on a directive", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            cursor_at(bufnr, 1)
            manager:run_directive(bufnr)
            assert.equal(0, #calls_of("agent.prompt"))
            assert.equal(1, #notices)
        end)
    end)

    describe("build_prompt", function()
        it(
            "names the section, its instructions, the outline, and the doc tools",
            function()
                local Parser = require("tend.collab.parser")
                local sections = Parser.parse(DOC)
                local text = ManagerMod.build_prompt(
                    "file:///d.md",
                    sections[2],
                    sections,
                    { "existing" }
                )
                for _, needle in ipairs({
                    "file:///d.md",
                    'section_id "sec-auth"',
                    "role: security",
                    "Threat-model login.",
                    "- sec-spec: # Spec",
                    "- sec-alternatives: ## Alternatives",
                    "existing",
                    "doc_read_section",
                    "doc_set_status",
                    "doc_post_comment",
                }) do
                    assert.truthy(text:find(needle, 1, true))
                end
            end
        )
    end)

    describe("roster", function()
        it("lists directive sections and jumps to the picked one", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            cursor_at(bufnr, 0)
            manager:open_roster(bufnr)
            local roster_win = vim.api.nvim_get_current_win()
            local lines = vim.api.nvim_buf_get_lines(
                vim.api.nvim_win_get_buf(roster_win),
                0,
                -1,
                false
            )
            assert.equal(2, #lines)
            assert.truthy(lines[1]:find("sec-auth", 1, true))
            vim.api.nvim_win_set_cursor(roster_win, { 2, 0 })
            vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
            assert.equal(bufnr, vim.api.nvim_get_current_buf())
            assert.equal(8, vim.api.nvim_win_get_cursor(0)[1])
        end)
    end)

    describe("review hardening", function()
        it(
            "keeps existing section IDs attached to their live extmarks when a duplicate heading is inserted above",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                push("collab_proposal_created", {
                    proposal = proposal({
                        proposal_id = "p-alt",
                        section_id = "sec-alternatives",
                        new_text = "Option A refined",
                    }),
                })
                -- Insert a duplicate "## Alternatives" section directly above
                -- the existing one (row 7). Neovim shifts the existing
                -- sec-alternatives extmark down with "Option A".
                vim.api.nvim_buf_set_lines(bufnr, 7, 7, false, {
                    "## Alternatives",
                    "Brand new option",
                })
                manager:sync(bufnr)

                local orig = anchors:get(bufnr, "sec-alternatives")
                --- @cast orig -nil
                assert.equal("Option A", orig.content)
                local dup = anchors:get(bufnr, "sec-alternatives-2")
                --- @cast dup -nil
                assert.equal("Brand new option", dup.content)

                -- Cursor on the newly inserted duplicate must NOT accept the
                -- original section's proposal; cursor on original DOES.
                cursor_at(bufnr, 8)
                manager:accept_under_cursor(bufnr)
                assert.equal(0, #calls_of("collab.resolve_proposal"))
                cursor_at(bufnr, 11)
                manager:accept_under_cursor(bufnr)
                assert.equal(1, #calls_of("collab.resolve_proposal"))
            end
        )

        it(
            "retries anchor sync after a daemon error instead of advancing last_wire_anchors",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                vim.api.nvim_buf_set_lines(
                    bufnr,
                    -1,
                    -1,
                    false,
                    { "## Risks", "none yet" }
                )
                replies["collab.sync_anchors"] = {
                    err = { code = -32000, message = "temporary failure" },
                }
                local ok1 = nil
                manager:sync(bufnr, function(ok)
                    ok1 = ok
                end)
                assert.is_false(ok1)
                assert.equal(1, #calls_of("collab.sync_anchors"))

                -- Daemon recovers: next sync must still send the unacked anchors.
                replies["collab.sync_anchors"] = function(params)
                    return { result = { anchors = params.anchors } }
                end
                local ok2 = nil
                manager:sync(bufnr, function(ok)
                    ok2 = ok
                end)
                assert.is_true(ok2)
                assert.equal(2, #calls_of("collab.sync_anchors"))
                -- Now acknowledged: a third sync with no changes is skipped.
                manager:sync(bufnr)
                assert.equal(2, #calls_of("collab.sync_anchors"))
            end
        )

        it(
            "coalesces concurrent syncs and waits for in-flight sync before completing waiters",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                --- @type { params: table, cb: fun(err: table|nil, result: any) }[]
                local pending = {}
                replies["collab.sync_anchors"] = function(params, cb)
                    table.insert(pending, { params = params, cb = cb })
                    return nil
                end

                vim.api.nvim_buf_set_lines(
                    bufnr,
                    -1,
                    -1,
                    false,
                    { "## Risks", "v1" }
                )
                local done1, done2 = nil, nil
                manager:sync(bufnr, function(ok)
                    done1 = ok
                end)
                assert.equal(1, #pending)
                assert.is_nil(done1)

                vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "v2" })
                manager:sync(bufnr, function(ok)
                    done2 = ok
                end)
                -- Second sync is coalesced behind the in-flight one.
                assert.equal(1, #pending)
                assert.is_nil(done2)

                pending[1].cb(nil, { anchors = pending[1].params.anchors })
                assert.is_true(done1)
                assert.is_nil(done2)
                assert.equal(2, #pending)

                pending[2].cb(nil, { anchors = pending[2].params.anchors })
                assert.is_true(done2)
            end
        )

        it(
            "captures the target directive before an async anchor sync even if cursor moves",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                --- @type (fun(err: table|nil, result: any))|nil
                local sync_cb = nil
                --- @type table|nil
                local sync_params = nil
                replies["collab.sync_anchors"] = function(params, cb)
                    sync_params = params
                    sync_cb = cb
                    return nil
                end

                -- Edit doc so sync actually goes over the wire, place cursor
                -- on sec-auth (row 5), invoke run_directive, then move cursor
                -- onto sec-alternatives (row 9) BEFORE sync replies.
                vim.api.nvim_buf_set_lines(bufnr, 5, 6, false, { "edited" })
                cursor_at(bufnr, 5)
                manager:run_directive(bufnr)
                assert.is_not_nil(sync_cb)
                --- @cast sync_cb -nil
                --- @cast sync_params -nil
                cursor_at(bufnr, 9)

                sync_cb(nil, { anchors = sync_params.anchors })
                assert.same({ "agy" }, started)
                local prompts = calls_of("agent.prompt")
                assert.equal(1, #prompts)
                assert.truthy(
                    prompts[1].params.text:find('"sec-auth"', 1, true)
                )
            end
        )

        it(
            "re-dispatches when provider or role changes without force",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                manager:run_directive(bufnr)
                assert.equal(1, #calls_of("agent.prompt"))

                -- Change role= without changing prompt text.
                vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, {
                    "<!-- @tend id=sec-auth role=reviewer provider=agy -->",
                })
                manager:run_directive(bufnr)
                assert.equal(2, #calls_of("agent.prompt"))
                assert.same({ "agy" }, started)

                -- Change provider= without changing prompt text.
                vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, {
                    "<!-- @tend id=sec-auth role=reviewer provider=claude -->",
                })
                manager:run_directive(bufnr)
                assert.equal(3, #calls_of("agent.prompt"))
                assert.same({ "agy", "claude" }, started)
            end
        )

        it(
            "leaves a failed agent.prompt eligible for retry without force",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                replies["agent.prompt"] = {
                    err = { code = -32000, message = "agent busy" },
                }
                manager:run_directive(bufnr)
                assert.equal(1, #calls_of("agent.prompt"))

                replies["agent.prompt"] = { result = { status = "ok" } }
                manager:run_directive(bufnr)
                assert.equal(2, #calls_of("agent.prompt"))
                -- Now succeeded: a third run without force is skipped.
                manager:run_directive(bufnr)
                assert.equal(2, #calls_of("agent.prompt"))
            end
        )

        it(
            "reserves a directive while its session is starting so concurrent runs do not spawn duplicates",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                --- @type (fun(session_id: string|nil))[]
                local finish_starts = {}
                on_start_session = function(_, cb, _)
                    table.insert(finish_starts, cb)
                end

                manager:run_directive(bufnr)
                manager:run_directive(bufnr)
                assert.same({ "agy" }, started)
                -- Run-all reserves sec-alternatives too, and a repeated run-all
                -- spawns no duplicates for either directive.
                manager:run_directive(bufnr, true)
                manager:run_directive(bufnr, true)
                assert.same({ "agy", "claude" }, started)
                assert.equal(0, #calls_of("agent.prompt"))

                finish_starts[1]("session-1")
                finish_starts[2]("session-2")
                assert.equal(2, #calls_of("agent.prompt"))
            end
        )

        it(
            "aborts delayed prompt cleanly if the directive was removed while its session was starting",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                --- @type (fun(session_id: string|nil))|nil
                local finish_start = nil
                on_start_session = function(_, cb, _)
                    finish_start = cb
                end

                manager:run_directive(bufnr)
                -- Remove the fenced sec-auth directive while agent.start is pending.
                vim.api.nvim_buf_set_lines(bufnr, 2, 7, false, {})
                assert.is_not_nil(finish_start)
                --- @cast finish_start -nil
                finish_start("session-1")
                assert.equal(0, #calls_of("agent.prompt"))
            end
        )

        it(
            "orders collab.close after a pending collab.open and serializes rapid close/reopen on the same URI",
            function()
                local bufnr, uri = make_doc()
                --- @type { method: string, params: table, cb: fun(err: table|nil, result: any) }[]
                local inflight = {}
                replies["collab.open"] = function(params, cb)
                    table.insert(
                        inflight,
                        { method = "collab.open", params = params, cb = cb }
                    )
                    return nil
                end
                replies["collab.close"] = function(params, cb)
                    table.insert(
                        inflight,
                        { method = "collab.close", params = params, cb = cb }
                    )
                    return nil
                end

                manager:open(bufnr)
                assert.equal(1, #inflight)
                assert.equal("collab.open", inflight[1].method)

                -- Close while open #1 is still in flight, then immediately reopen.
                manager:close(bufnr)
                manager:open(bufnr, { apply_mode = "direct" })
                -- Neither close nor open #2 should have been sent yet.
                assert.equal(1, #inflight)

                -- Complete open #1 -> triggers queued collab.close.
                inflight[1].cb(nil, {
                    uri = uri,
                    stream_id = "doc:ws1:1",
                    apply_mode = "staged",
                    anchors = {},
                })
                assert.equal(2, #inflight)
                assert.equal("collab.close", inflight[2].method)

                -- Complete collab.close -> triggers queued open #2.
                inflight[2].cb(nil, { closed = true })
                assert.equal(3, #inflight)
                assert.equal("collab.open", inflight[3].method)
                assert.equal("direct", inflight[3].params.apply_mode)

                inflight[3].cb(nil, {
                    uri = uri,
                    stream_id = "doc:ws1:2",
                    apply_mode = "direct",
                    anchors = {},
                })
                assert.is_true(manager:is_open(bufnr))
                assert.equal("direct", vim.b[bufnr].tend_collab_mode)
            end
        )

        it(
            "reopens collab under the new URI on BufFilePost buffer rename",
            function()
                local bufnr, old_uri = make_doc()
                manager:open(bufnr, { apply_mode = "direct" })
                local new_path = vim.fn.tempname() .. "-renamed.md"
                table.insert(tempfiles, new_path)
                vim.api.nvim_buf_call(bufnr, function()
                    vim.cmd("silent file " .. vim.fn.fnameescape(new_path))
                end)
                local new_uri = Uri.from_bufnr(bufnr)
                assert.are_not.equal(old_uri, new_uri)

                local closes = calls_of("collab.close")
                assert.equal(1, #closes)
                assert.equal(old_uri, closes[1].params.uri)

                local opens = calls_of("collab.open")
                assert.equal(2, #opens)
                assert.equal(new_uri, opens[2].params.uri)
                assert.equal("direct", opens[2].params.apply_mode)
                assert.is_true(manager:is_open(bufnr))
            end
        )

        it(
            "restores existing buffer-local mappings when collab closes",
            function()
                local bufnr = make_doc()
                local BufHelpers = require("tend.utils.buf_helpers")
                local original_called = 0
                BufHelpers.keymap_set(bufnr, "n", "ga", function()
                    original_called = original_called + 1
                end, { desc = "user ga", silent = true })

                manager:open(bufnr)
                cursor_at(bufnr, 0)
                local during = vim.fn.maparg("ga", "n", false, true)
                assert.equal("tend: accept collab proposal", during.desc)

                manager:close(bufnr)
                local restored = vim.fn.maparg("ga", "n", false, true)
                assert.equal(1, restored.buffer)
                assert.equal("user ga", restored.desc)
                restored.callback()
                assert.equal(1, original_called)
            end
        )

        it(
            "respects explicit mode on delegate keymaps without overwriting normal with visual",
            function()
                local cfg = vim.deepcopy(require("tend.config_default").collab)
                cfg.keymaps.delegate = { { "<localLeader>td", mode = "n" } }
                local custom = ManagerMod.Manager.new({
                    request = function(method, params, cb)
                        table.insert(
                            calls,
                            { method = method, params = params }
                        )
                        local reply = replies[method]
                        if type(reply) == "function" then
                            reply = reply(params, cb)
                        end
                        if reply and cb then
                            cb(reply.err, reply.result)
                        end
                    end,
                    subscriber = {
                        track = function(_, spec)
                            table.insert(tracked, spec)
                        end,
                        untrack = function(_, stream_id)
                            table.insert(untracked, stream_id)
                        end,
                    },
                    anchors = anchors,
                    workspace = function()
                        return workspace
                    end,
                    start_session = function(provider, cb)
                        table.insert(started, provider)
                        cb("session-" .. #started)
                    end,
                    default_provider = function()
                        return default_provider
                    end,
                    config = cfg,
                    sync_delay_ms = 10000,
                })
                local bufnr = make_doc()
                custom:open(bufnr)
                cursor_at(bufnr, 0)
                local nmap = vim.fn.maparg("<localLeader>td", "n", false, true)
                local xmap = vim.fn.maparg("<localLeader>td", "x", false, true)
                assert.equal(1, nmap.buffer)
                assert.equal("tend: insert @tend directive", nmap.desc)
                assert.same({}, xmap)
                custom:dispose()
            end
        )

        it(
            "selects a freshly inserted directive under the cursor using parsed ranges before sync",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                -- Insert a brand-new fenced directive INSIDE sec-alternatives
                -- without running sync yet (stale extmark still covers it).
                vim.api.nvim_buf_set_lines(bufnr, 9, 9, false, {
                    "<!-- @tend id=sec-new role=qa provider=claude -->",
                    "> Add tests.",
                    "<!-- @tend:content id=sec-new -->",
                    "todo",
                    "<!-- @tend:end id=sec-new -->",
                })
                cursor_at(bufnr, 12) -- "todo" inside sec-new
                manager:run_directive(bufnr)
                local prompts = calls_of("agent.prompt")
                assert.equal(1, #prompts)
                assert.truthy(prompts[1].params.text:find('"sec-new"', 1, true))
            end
        )

        it(
            "recovers wedged syncs and open/close queues across disconnect and reconnect",
            function()
                local bufnr, uri = make_doc()
                manager:open(bufnr)
                vim.api.nvim_buf_set_lines(
                    bufnr,
                    -1,
                    -1,
                    false,
                    { "## Risks", "v1" }
                )
                local reconnected = false
                replies["collab.sync_anchors"] = function(params)
                    if not reconnected then
                        return nil -- never replies before disconnect
                    end
                    return { result = { anchors = params.anchors } }
                end
                local sync_ok = nil
                manager:sync(bufnr, function(ok)
                    sync_ok = ok
                end)
                assert.is_nil(sync_ok)

                manager:on_disconnect()
                assert.is_false(sync_ok)

                -- Reconnect re-opens the document and re-syncs fresh anchors.
                reconnected = true
                manager:on_reconnect()
                local opens = calls_of("collab.open")
                assert.equal(2, #opens)
                assert.equal(uri, opens[2].params.uri)
                assert.equal("sec-risks", opens[2].params.anchors[4].id)
            end
        )

        it("honors explicit section id edits during reconciliation", function()
            local bufnr = make_doc()
            manager:open(bufnr)
            -- Rename id=sec-auth -> id=sec-login in-place.
            vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, {
                "<!-- @tend id=sec-login role=security provider=agy -->",
            })
            vim.api.nvim_buf_set_lines(bufnr, 4, 5, false, {
                "<!-- @tend:content id=sec-login -->",
            })
            vim.api.nvim_buf_set_lines(bufnr, 6, 7, false, {
                "<!-- @tend:end id=sec-login -->",
            })
            manager:sync(bufnr)
            assert.is_nil(anchors:get(bufnr, "sec-auth"))
            local renamed = anchors:get(bufnr, "sec-login")
            --- @cast renamed -nil
            assert.equal("existing", renamed.content)
        end)

        it(
            "invalidates cached directive sessions when they end or are stopped",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                cursor_at(bufnr, 5)
                manager:run_directive(bufnr)
                assert.same({ "agy" }, started)

                -- Simulate session stopped via explicit invalidation.
                manager:invalidate_session("session-1")
                manager:run_directive(bufnr, false, true)
                assert.same({ "agy", "agy" }, started)

                -- Simulate agent.prompt failing because session ended.
                replies["agent.prompt"] = {
                    err = { code = -32001, message = "session not found" },
                }
                manager:run_directive(bufnr, false, true)
                replies["agent.prompt"] = { result = { status = "ok" } }
                manager:run_directive(bufnr, false, true)
                assert.same({ "agy", "agy", "agy" }, started)
                local prompts = calls_of("agent.prompt")
                assert.equal("session-3", prompts[#prompts].params.session_id)
            end
        )

        it(
            "captures the delegation target before vim.ui.input so cursor/edits during prompt do not misplace it",
            function()
                local bufnr = make_doc()
                cursor_at(bufnr, 1) -- "lead"
                local input = spy.stub(vim.ui, "input")
                table.insert(stubs, input)
                --- @type fun(val: string|nil)[]
                local pending_inputs = {}
                input:invokes(function(_, on_confirm)
                    table.insert(pending_inputs, on_confirm)
                end)

                manager:delegate(bufnr, {})
                -- While Role prompt is open, move cursor to EOF and insert a
                -- line at the very top of the buffer!
                cursor_at(bufnr, 9)
                vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "top" })

                pending_inputs[1]("reviewer")
                pending_inputs[2]("Check lead")
                -- Inserted directly after shifted "lead" (row 2 -> inserted at row 3).
                assert.same({
                    "<!-- @tend id=sec-reviewer role=reviewer provider=claude -->",
                    "> Check lead",
                    "<!-- @tend:content id=sec-reviewer -->",
                    "<!-- @tend:end id=sec-reviewer -->",
                }, vim.api.nvim_buf_get_lines(
                    bufnr,
                    3,
                    7,
                    false
                ))
            end
        )

        it(
            "preserves the document workspace when reopening after a rename within the same worktree",
            function()
                local root = vim.fn.tempname()
                vim.fn.mkdir(root, "p")
                workspace = { workspace_id = "ws-a", worktree_root = root }
                local old_path = root .. "/a.md"
                local new_path = root .. "/b.md"
                table.insert(tempfiles, old_path)
                table.insert(tempfiles, new_path)
                local bufnr = vim.fn.bufadd(old_path)
                vim.fn.bufload(bufnr)
                vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, DOC)
                table.insert(buffers, bufnr)

                manager:open(bufnr)
                -- Switch global workspace to ws-b before renaming within ws-a.
                workspace = { workspace_id = "ws-b", worktree_root = "/other" }
                vim.api.nvim_buf_call(bufnr, function()
                    vim.cmd("silent file " .. vim.fn.fnameescape(new_path))
                end)
                local opens = calls_of("collab.open")
                assert.equal(2, #opens)
                assert.equal("ws-a", opens[2].params.workspace_id)
                assert.equal(root, opens[2].params.worktree_root)
                vim.fn.delete(root, "rf")
            end
        )

        it(
            "clears the staged status banner when the last proposal is resolved",
            function()
                local bufnr = make_doc()
                manager:open(bufnr)
                push("collab_agent_status", {
                    section_id = "sec-auth",
                    state = "staged",
                    message = "ready",
                })
                push("collab_proposal_created", { proposal = proposal() })
                assert.equal(1, #banners(bufnr))
                assert.equal(1, #marks(bufnr, OverlayMod.NS_PROPOSALS))

                push("collab_proposal_resolved", {
                    proposal_id = "p1",
                    section_id = "sec-auth",
                    status = "rejected",
                })
                assert.equal(0, #marks(bufnr, OverlayMod.NS_PROPOSALS))
                assert.equal(0, #banners(bufnr))
            end
        )
    end)
end)
