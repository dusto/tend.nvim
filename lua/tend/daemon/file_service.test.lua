local assert = require("tests.helpers.assert")
local rpc = require("tend.rpc.client")
local Uri = require("tend.uri")

describe("tend.daemon.file_service", function()
    local FileServiceMod = require("tend.daemon.file_service")

    -- A provider (colon-called) that records its calls and returns canned
    -- results, so dispatch is tested without touching real buffers.
    local function fake_provider()
        local rec = { calls = {} }
        rec.read_buffer = function(_, uri)
            rec.calls.read_buffer = { uri }
            return { content = "x\n", base = { changedtick = 3 }, open = true }
        end
        rec.write_buffer = function(_, uri, content, base)
            rec.calls.write_buffer = { uri, content, base }
            if base and base.changedtick == 99 then
                return nil, { code = -32600, message = "conflict" }
            end
            return { base = { changedtick = 4 } }
        end
        rec.patch_buffer = function(_, params)
            rec.calls.patch_buffer = { params }
            if params.base_section_hash == "stale" then
                return nil,
                    {
                        code = 1002,
                        message = "patch_buffer: section hash mismatch",
                        data = { uri = params.uri },
                    }
            end
            return { base = { changedtick = 5 }, section_hash = "h2" }
        end
        return rec
    end

    local function fake_client()
        local sent = {}
        local client = rpc.Client.new({
            writer = function(data)
                table.insert(sent, vim.json.decode(vim.trim(data)))
            end,
        })
        return client, sent
    end

    local function frame(msg)
        return vim.json.encode(msg) .. "\n"
    end

    local function new_service()
        local provider = fake_provider()
        local svc = FileServiceMod.FileService.new({
            provider = provider --[[@as tend.daemon.FileProvider]],
        })
        return svc, provider
    end

    it("exposes its provider's anchor store for collab mode", function()
        local store = require("tend.daemon.anchor_store").AnchorStore.new()
        local provider = require("tend.daemon.file_provider").FileProvider.new({
            anchors = store,
        })
        local svc = FileServiceMod.FileService.new({ provider = provider })
        assert.is_true(rawequal(store, svc:anchor_store()))
    end)

    it(
        "read_buffer forwards the uri and replies with the provider result",
        function()
            local svc, provider = new_service()
            local client, sent = fake_client()
            svc:bootstrap(client)

            client:feed(frame({
                jsonrpc = "2.0",
                id = 1,
                method = FileServiceMod.METHOD_READ_BUFFER,
                params = { uri = "file:///a.lua" },
            }))
            assert.equal("file:///a.lua", provider.calls.read_buffer[1])
            assert.equal("x\n", sent[1].result.content)
            assert.is_nil(sent[1].error)
        end
    )

    it(
        "write_buffer forwards uri/content/base and replies with the new base",
        function()
            local svc, provider = new_service()
            local client, sent = fake_client()
            svc:bootstrap(client)

            client:feed(frame({
                jsonrpc = "2.0",
                id = 2,
                method = FileServiceMod.METHOD_WRITE_BUFFER,
                params = {
                    uri = "file:///a.lua",
                    content = "new\n",
                    base = { changedtick = 7 },
                },
            }))
            assert.equal("file:///a.lua", provider.calls.write_buffer[1])
            assert.equal("new\n", provider.calls.write_buffer[2])
            assert.same({ changedtick = 7 }, provider.calls.write_buffer[3])
            assert.equal(4, sent[1].result.base.changedtick)
            assert.is_nil(sent[1].error)
        end
    )

    it("write_buffer surfaces a provider conflict as an error reply", function()
        local svc = new_service()
        local client, sent = fake_client()
        svc:bootstrap(client)

        client:feed(frame({
            jsonrpc = "2.0",
            id = 3,
            method = FileServiceMod.METHOD_WRITE_BUFFER,
            params = {
                uri = "file:///a.lua",
                content = "new\n",
                base = { changedtick = 99 },
            },
        }))
        assert.is_nil(sent[1].result)
        assert.equal("conflict", sent[1].error.message)
    end)

    it("degrades to an empty uri on malformed read params", function()
        local svc, provider = new_service()
        local client, sent = fake_client()
        svc:bootstrap(client)

        client:feed(frame({
            jsonrpc = "2.0",
            id = 4,
            method = FileServiceMod.METHOD_READ_BUFFER,
        }))
        assert.equal("", provider.calls.read_buffer[1])
        assert.equal(4, sent[1].id)
    end)

    it("patch_buffer forwards params and replies with the result", function()
        local svc, provider = new_service()
        local client, sent = fake_client()
        svc:bootstrap(client)

        local params = {
            uri = "file:///a.lua",
            anchor_id = "s1",
            base_section_hash = "h1",
            new_text = "x",
        }
        client:feed(frame({
            jsonrpc = "2.0",
            id = 5,
            method = FileServiceMod.METHOD_PATCH_BUFFER,
            params = params,
        }))
        assert.equal("editor.patch_buffer", FileServiceMod.METHOD_PATCH_BUFFER)
        assert.same(params, provider.calls.patch_buffer[1])
        assert.equal(5, sent[1].result.base.changedtick)
        assert.equal("h2", sent[1].result.section_hash)
        assert.is_nil(sent[1].error)
    end)

    it("patch_buffer surfaces a provider conflict as an error reply", function()
        local svc = new_service()
        local client, sent = fake_client()
        svc:bootstrap(client)

        client:feed(frame({
            jsonrpc = "2.0",
            id = 6,
            method = FileServiceMod.METHOD_PATCH_BUFFER,
            params = {
                uri = "file:///a.lua",
                anchor_id = "s1",
                base_section_hash = "stale",
                new_text = "x",
            },
        }))
        assert.is_nil(sent[1].result)
        assert.equal(
            "patch_buffer: section hash mismatch",
            sent[1].error.message
        )
        assert.equal(1002, sent[1].error.code)
        assert.same({ uri = "file:///a.lua" }, sent[1].error.data)
    end)

    it("patch_buffer passes an empty table on malformed params", function()
        local svc, provider = new_service()
        local client, sent = fake_client()
        svc:bootstrap(client)

        client:feed(frame({
            jsonrpc = "2.0",
            id = 7,
            method = FileServiceMod.METHOD_PATCH_BUFFER,
        }))
        assert.same({}, provider.calls.patch_buffer[1])
        assert.equal(7, sent[1].id)
    end)

    it("drives a real provider: anchor patch survives outside edits", function()
        local FileProviderMod = require("tend.daemon.file_provider")
        local prov = FileProviderMod.FileProvider.new()
        local svc = FileServiceMod.FileService.new({ provider = prov })
        local client, sent = fake_client()
        svc:bootstrap(client)

        local bufnr = vim.fn.bufadd(vim.fn.tempname() .. ".lua")
        vim.fn.bufload(bufnr)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "a", "b", "c" })
        local range = prov.anchors:set(bufnr, "s1", 1, 2)
        --- @cast range -nil
        vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "top" })

        client:feed(frame({
            jsonrpc = "2.0",
            id = 8,
            method = FileServiceMod.METHOD_PATCH_BUFFER,
            params = {
                uri = Uri.from_bufnr(bufnr),
                anchor_id = "s1",
                base_section_hash = range.section_hash,
                new_text = "B",
            },
        }))
        local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        vim.api.nvim_buf_delete(bufnr, { force = true })
        assert.is_nil(sent[1].error)
        assert.equal(vim.fn.sha256("B"), sent[1].result.section_hash)
        assert.same({ "top", "a", "B", "c" }, lines)
    end)
end)
