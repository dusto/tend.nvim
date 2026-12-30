local assert = require("tests.helpers.assert")
local rpc = require("tend.rpc.client")

describe("tend.approval.manager", function()
    local ManagerMod = require("tend.approval.manager")

    -- A fake transport: captures every framed message the manager sends.
    local function fake_client()
        local sent = {}
        local client = rpc.Client.new({
            writer = function(data)
                table.insert(sent, vim.json.decode(vim.trim(data)))
            end,
        })
        return client, sent
    end

    -- Encode a peer->client message the way the daemon would frame it.
    local function frame(msg)
        return vim.json.encode(msg) .. "\n"
    end

    -- A view stub recording how the manager drives it.
    local function fake_view()
        return {
            shows = 0,
            refreshes = 0,
            show = function(self)
                self.shows = self.shows + 1
            end,
            refresh = function(self)
                self.refreshes = self.refreshes + 1
            end,
        }
    end

    --- @return tend.approval.Manager manager
    --- @return table view
    --- @return string[] errors
    local function new_manager()
        local view = fake_view()
        local errors = {}
        local manager = ManagerMod.Manager.new({
            view = view,
            on_error = function(msg)
                table.insert(errors, msg)
            end,
        })
        return manager, view, errors
    end

    local raise_params = {
        session_id = "ses-1",
        kind = "approval",
        approval_id = "ap-2",
        prompt = "run make?",
        expires_at = "2026-06-09T12:00:00Z",
        detail = {
            kind = "pane_run",
            pane_run = { pane_id = "pn-1", command = "make", cwd = "/repo" },
        },
    }

    -- Bootstrap a manager and complete its initial sync with the given pending
    -- summaries, returning the wired client + captured frames.
    local function bootstrapped(manager, approvals)
        local client, sent = fake_client()
        manager:bootstrap(client)
        client:feed(frame({
            jsonrpc = "2.0",
            id = sent[#sent].id,
            result = { approvals = approvals },
        }))
        return client, sent
    end

    it("bootstrap syncs pending approvals from approval.list", function()
        local manager, view = new_manager()
        local _, sent = bootstrapped(manager, {
            {
                approval_id = "ap-1",
                session_id = "ses-1",
                kind = "file_edit",
                display = { title = "Edit a.go", diff = "+a" },
                detail = {
                    kind = "file_edit",
                    file_edit = {
                        change_set_id = "cs-1",
                        targets = {
                            {
                                uri = "a.go",
                                base = { changedtick = 1 },
                                diff = "+a",
                            },
                        },
                    },
                },
            },
        })
        assert.equal(ManagerMod.METHOD_LIST, sent[1].method)
        assert.equal(1, manager.model:count())
        local focused = manager.model:focused() --[[@as table]]
        assert.equal("file_edit", focused.kind)
        assert.equal("ses-1", focused.session_id)
        -- Only the daemon-built display is kept for rendering (G-0013 R2).
        assert.equal("Edit a.go", focused.display.title)
        assert.is_nil(focused.detail)
        assert.equal(1, view.shows)
    end)

    it("bootstrap with nothing pending refreshes instead of showing", function()
        local manager, view = new_manager()
        bootstrapped(manager, {})
        assert.equal(0, manager.model:count())
        assert.equal(0, view.shows)
        assert.equal(1, view.refreshes)
    end)

    it("prompt.raise adds the approval and shows the view", function()
        local manager, view = new_manager()
        local client = bootstrapped(manager, {})
        client:feed(frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = raise_params,
        }))
        assert.equal(1, manager.model:count())
        local focused = manager.model:focused() --[[@as table]]
        assert.equal("ap-2", focused.approval_id)
        assert.equal("pane_run", focused.kind)
        assert.equal(1, view.shows)
    end)

    it("ignores clarification prompts", function()
        local manager, view = new_manager()
        local client = bootstrapped(manager, {})
        client:feed(frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = {
                session_id = "ses-1",
                kind = "clarification",
                prompt = "which file?",
            },
        }))
        assert.equal(0, manager.model:count())
        assert.equal(0, view.shows)
    end)

    it("a duplicate prompt.raise does not re-show the view", function()
        local manager, view = new_manager()
        local client = bootstrapped(manager, {})
        local raise = frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = raise_params,
        })
        client:feed(raise)
        client:feed(raise)
        assert.equal(1, manager.model:count())
        assert.equal(1, view.shows)
    end)

    it(
        "respond approves but keeps the approval until approval_resolved",
        function()
            local manager, view = new_manager()
            local client, sent = bootstrapped(manager, {})
            client:feed(frame({
                jsonrpc = "2.0",
                method = ManagerMod.METHOD_PROMPT_RAISE,
                params = raise_params,
            }))
            manager:respond("ap-2", true)
            local respond = sent[#sent]
            assert.equal(ManagerMod.METHOD_RESPOND, respond.method)
            assert.same(
                { approval_id = "ap-2", approved = true },
                respond.params
            )
            client:feed(frame({
                jsonrpc = "2.0",
                id = respond.id,
                result = vim.empty_dict(),
            }))
            -- G-0015 R1: our own successful respond does not remove it.
            assert.equal(1, manager.model:count())
            assert.is_true(manager.model:get("ap-2").sent)
            assert.is_true(view.refreshes > 0)
            manager:handle_event({
                type = ManagerMod.EVENT_RESOLVED,
                payload = { approval_id = "ap-2", approved = true },
            })
            assert.equal(0, manager.model:count())
        end
    )

    it("a respond error is pinned on the approval until dismissed", function()
        local manager, view, errors = new_manager()
        local client, sent = bootstrapped(manager, {})
        client:feed(frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = raise_params,
        }))
        manager:respond("ap-2", false)
        local respond = sent[#sent]
        client:feed(frame({
            jsonrpc = "2.0",
            id = respond.id,
            error = { code = -32000, message = "approval is stale" },
        }))
        assert.equal(1, #errors)
        assert.is_not_nil(errors[1]:find("approval is stale", 1, true))
        -- G-0015 R2: the failure stays visible on the approval, the float is
        -- shown, and nothing re-syncs it away behind the user's back.
        -- One show for the prompt.raise, one more to surface the failure.
        assert.equal(2, view.shows)
        assert.equal(ManagerMod.METHOD_RESPOND, sent[#sent].method)
        local err = (manager.model:get("ap-2") or {}).error or ""
        assert.is_not_nil(err:find("approval is stale", 1, true))
        -- Dismissing re-syncs, which reconciles the stale approval away.
        manager:dismiss("ap-2")
        local resync = sent[#sent]
        assert.equal(ManagerMod.METHOD_LIST, resync.method)
        client:feed(frame({
            jsonrpc = "2.0",
            id = resync.id,
            result = { approvals = {} },
        }))
        assert.equal(0, manager.model:count())
    end)

    it(
        "a stale id answered after a reconnect is reconciled on dismiss",
        function()
            local manager, view, errors = new_manager()
            local client, sent = bootstrapped(manager, {
                {
                    approval_id = "ap-1",
                    session_id = "ses-1",
                    kind = "pane_open",
                    detail = {
                        kind = "pane_open",
                        pane_open = { cwd = "/repo" },
                    },
                },
            })
            assert.equal(1, manager.model:count())
            -- The connection drops; pending state is kept for the next bootstrap.
            manager:disconnected()
            assert.equal(1, manager.model:count())
            -- Reconnect: the re-list was served just before the daemon evicted
            -- the approval, so the snapshot still shows it and the user answers
            -- an id that is already gone.
            client, sent = bootstrapped(manager, {
                {
                    approval_id = "ap-1",
                    session_id = "ses-1",
                    kind = "pane_open",
                    detail = {
                        kind = "pane_open",
                        pane_open = { cwd = "/repo" },
                    },
                },
            })
            manager:respond("ap-1", true)
            client:feed(frame({
                jsonrpc = "2.0",
                id = sent[#sent].id,
                error = {
                    code = -32602,
                    message = "approvals: unknown or already-resolved approval",
                },
            }))
            assert.equal(1, #errors)
            assert.is_not_nil(manager.model:get("ap-1").error)
            assert.is_true(view.shows > 0)
            manager:dismiss("ap-1")
            local resync = sent[#sent]
            assert.equal(ManagerMod.METHOD_LIST, resync.method)
            client:feed(frame({
                jsonrpc = "2.0",
                id = resync.id,
                result = { approvals = {} },
            }))
            assert.equal(0, manager.model:count())
        end
    )

    it("respond sends an always choice", function()
        local manager = new_manager()
        local client, sent = bootstrapped(manager, {})
        client:feed(frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = raise_params,
        }))
        manager:respond("ap-2", false, "reject_always")
        assert.same(
            { approval_id = "ap-2", approved = false, choice = "reject_always" },
            sent[#sent].params
        )
    end)

    it("respond without a connection reports an error", function()
        local manager, _, errors = new_manager()
        manager:respond("ap-2", true)
        assert.equal(1, #errors)
    end)

    it("an approval_resolved event clears the entry", function()
        local manager, view = new_manager()
        local client = bootstrapped(manager, {})
        client:feed(frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = raise_params,
        }))
        local refreshes = view.refreshes
        manager:handle_event({
            type = ManagerMod.EVENT_RESOLVED,
            payload = { approval_id = "ap-2", approved = false },
        })
        assert.equal(0, manager.model:count())
        assert.equal(refreshes + 1, view.refreshes)
    end)

    it("an approval_resolved event for an unknown id is ignored", function()
        local manager, view = new_manager()
        bootstrapped(manager, {})
        local refreshes = view.refreshes
        manager:handle_event({
            type = ManagerMod.EVENT_RESOLVED,
            payload = { approval_id = "zz", approved = true },
        })
        assert.equal(refreshes, view.refreshes)
    end)

    it("an approval_requested event for an unknown id syncs", function()
        local manager = new_manager()
        local _, sent = bootstrapped(manager, {})
        local before = #sent
        manager:handle_event({
            type = ManagerMod.EVENT_REQUESTED,
            payload = { approval_id = "zz", kind = "file_edit" },
        })
        assert.equal(before + 1, #sent)
        assert.equal(ManagerMod.METHOD_LIST, sent[#sent].method)
    end)

    it("sync reports the pending count to its callback", function()
        local manager = new_manager()
        local client, sent = bootstrapped(manager, {})
        local got_err, got_count
        manager:sync(function(err, count)
            got_err, got_count = err, count
        end)
        client:feed(frame({
            jsonrpc = "2.0",
            id = sent[#sent].id,
            result = {
                approvals = {
                    {
                        approval_id = "ap-1",
                        session_id = "ses-1",
                        kind = "pane_open",
                        detail = {
                            kind = "pane_open",
                            pane_open = { cwd = "/r" },
                        },
                    },
                },
            },
        }))
        assert.is_nil(got_err)
        assert.equal(1, got_count)
    end)

    it("sync without a connection reports through on_error", function()
        local manager, _, errors = new_manager()
        local got_err
        manager:sync(function(err)
            got_err = err
        end)
        assert.equal(1, #errors)
        assert.is_not_nil(errors[1]:find("not connected", 1, true))
        assert.is_not_nil(got_err)
    end)

    it("sync reports a list error to its callback", function()
        local manager = new_manager()
        local client, sent = bootstrapped(manager, {})
        local got_err
        manager:sync(function(err)
            got_err = err
        end)
        client:feed(frame({
            jsonrpc = "2.0",
            id = sent[#sent].id,
            error = { code = -32000, message = "boom" },
        }))
        assert.is_not_nil(got_err)
        assert.is_not_nil(got_err:find("boom", 1, true))
    end)

    it("an approval_requested event for a known id does not sync", function()
        local manager = new_manager()
        local client, sent = bootstrapped(manager, {})
        client:feed(frame({
            jsonrpc = "2.0",
            method = ManagerMod.METHOD_PROMPT_RAISE,
            params = raise_params,
        }))
        local before = #sent
        manager:handle_event({
            type = ManagerMod.EVENT_REQUESTED,
            payload = { approval_id = "ap-2", kind = "pane_run" },
        })
        assert.equal(before, #sent)
    end)
    describe("external approvals surface", function()
        local function gated(suppressed)
            local view = fake_view()
            local manager = ManagerMod.Manager.new({
                view = view,
                on_error = function() end,
                suppress_auto_show = function()
                    return suppressed.value
                end,
            })
            return manager, view
        end

        local function raise(client)
            client:feed(frame({
                jsonrpc = "2.0",
                method = ManagerMod.METHOD_PROMPT_RAISE,
                params = raise_params,
            }))
        end

        it(
            "tracks but does not auto-show prompt.raise while suppressed",
            function()
                local manager, view = gated({ value = true })
                local client = bootstrapped(manager, {})
                raise(client)
                assert.equal(1, manager.model:count())
                assert.equal(0, view.shows)
            end
        )

        it("does not auto-show a bootstrap sync while suppressed", function()
            local manager, view = gated({ value = true })
            bootstrapped(manager, {
                { approval_id = "ap-1", session_id = "s", kind = "pane_run" },
            })
            assert.equal(1, manager.model:count())
            assert.equal(0, view.shows)
        end)

        it("refreshes (never shows) a suppressed prompt.raise", function()
            local manager, view = gated({ value = true })
            local client = bootstrapped(manager, {})
            local before = view.refreshes
            raise(client)
            assert.equal(before + 1, view.refreshes)
            assert.equal(0, view.shows)
        end)

        it("a manual sync always shows", function()
            local manager, view = gated({ value = true })
            local client, sent = bootstrapped(manager, {})
            raise(client)
            manager:sync(nil, { manual = true })
            client:feed(frame({
                jsonrpc = "2.0",
                id = sent[#sent].id,
                result = {
                    approvals = {
                        {
                            approval_id = "ap-2",
                            session_id = "ses-1",
                            kind = "pane_run",
                        },
                    },
                },
            }))
            assert.equal(1, view.shows)
        end)

        it("releasing the owner shows pending approvals once", function()
            local flag = { value = true }
            local manager, view = gated(flag)
            local client = bootstrapped(manager, {})
            raise(client)
            assert.equal(0, view.shows)
            flag.value = false
            manager:external_owner_released()
            assert.equal(1, view.shows)
        end)

        it("releasing the owner with nothing pending shows nothing", function()
            local manager, view = gated({ value = false })
            bootstrapped(manager, {})
            manager:external_owner_released()
            assert.equal(0, view.shows)
        end)
    end)
end)
