--- Approval flow wiring over the daemon RPC client.
---
--- Approvals arrive as workspace-stream events (daemon >= 1.0.0): the connection
--- owner subscribes to the workspace stream and fans approval_requested /
--- approval_resolved here via handle_event, independent of which sessions the
--- editor follows. These events are lightweight signals (ids + kind), so an
--- approval_requested for an unknown id triggers sync() to pull the decision
--- context from approval.list; approval_resolved (any responder, including
--- daemon-side TTL expiry) clears the entry. sync() rebuilds the pending set
--- from approval.list — the durable snapshot — and bootstrap() runs it per
--- connection, so a reconnect recovers approvals raised while detached. Responses
--- go through approval.respond. An approval leaves the set only on
--- approval_resolved or an approval.list sync, never because our own respond
--- returned (G-0015 R1): a successful respond marks it "sent" until the event
--- arrives. A failed respond is pinned on the approval and shown in the float
--- until the user dismisses it, which re-syncs (G-0015 R2).
---
--- (handle_prompt still accepts a prompt.raise of kind "approval" for backward
--- compatibility, but daemon >= 1.0.0 no longer raises approvals that way — it is
--- the clarification transport now.)
local Logger = require("tend.utils.logger")
local Model = require("tend.approval.model")
local ViewMod = require("tend.approval.view")

local M = {}

-- Wire method names, matching the daemon contract.
M.METHOD_PROMPT_RAISE = "prompt.raise"
M.METHOD_LIST = "approval.list"
M.METHOD_RESPOND = "approval.respond"

-- Workspace-stream event types this manager reacts to.
M.EVENT_REQUESTED = "approval_requested"
M.EVENT_RESOLVED = "approval_resolved"

--- The view surface the manager drives (tend.approval.View satisfies it).
--- @class tend.approval.ViewSurface
--- @field show fun(self: any)
--- @field refresh fun(self: any)

--- Normalize a wire payload — a prompt.raise's params or an approval.list
--- summary — into a model approval. The operation kind and detail body live in
--- the ApprovalDetail ({ kind, <kind> = body }); a summary also carries the
--- kind on the envelope.
--- @param envelope table
--- @return tend.approval.Approval|nil
local function normalize(envelope)
    if type(envelope.approval_id) ~= "string" then
        return nil
    end
    local detail = envelope.detail
    if type(detail) ~= "table" then
        detail = {}
    end
    local kind = envelope.kind
    if kind == nil or kind == "approval" then
        kind = detail.kind
    end
    if type(kind) ~= "string" then
        return nil
    end
    --- @type tend.approval.Approval
    local approval = {
        approval_id = envelope.approval_id,
        session_id = envelope.session_id,
        kind = kind,
        detail = type(detail[kind]) == "table" and detail[kind] or nil,
    }
    if type(envelope.prompt) == "string" and envelope.prompt ~= "" then
        approval.prompt = envelope.prompt
    end
    if type(envelope.expires_at) == "string" then
        approval.expires_at = envelope.expires_at
    end
    return approval
end

--- @class tend.approval.Manager
--- @field model tend.approval.Model
--- @field private view tend.approval.ViewSurface
--- @field private client tend.rpc.Client|nil current connection, nil while down
--- @field private on_error fun(msg: string)
--- @field private suppress_auto_show fun(): boolean
local Manager = {}
Manager.__index = Manager
M.Manager = Manager

--- @class tend.approval.ManagerOpts
--- @field view? tend.approval.ViewSurface Override the default float view.
--- @field keys? tend.approval.ViewKeys Keymaps for the default view.
--- @field on_error? fun(msg: string) Reports respond/sync errors.
--- @field suppress_auto_show? fun(): boolean True while another client owns the approvals surface; defers the automatic popup (pending state and manual opens are unaffected).

--- @param opts? tend.approval.ManagerOpts
--- @return tend.approval.Manager
function Manager.new(opts)
    opts = opts or {}
    local model = Model.new()
    local self = setmetatable({
        model = model,
        client = nil,
        suppress_auto_show = opts.suppress_auto_show or function()
            return false
        end,
        on_error = opts.on_error or function(msg)
            Logger.notify(msg, vim.log.levels.ERROR)
        end,
    }, Manager)
    self.view = opts.view
        or ViewMod.View.new(model, {
            keys = opts.keys,
            respond = function(approval_id, approved)
                self:respond(approval_id, approved)
            end,
            dismiss = function(approval_id)
                self:dismiss(approval_id)
            end,
        }) --[[@as tend.approval.ViewSurface]]
    return self
end

--- Bind a freshly connected client: route its prompt.raise notifications here
--- and sync the pending set, so approvals raised while detached are recovered.
--- @param client tend.rpc.Client
function Manager:bootstrap(client)
    self.client = client
    client:on_notification(M.METHOD_PROMPT_RAISE, function(params)
        self:handle_prompt(params)
    end)
    self:sync()
end

--- Mark the connection lost. Pending state is retained for the next bootstrap.
function Manager:disconnected()
    self.client = nil
end

--- Automatic popup: shown unless an external client owns the surface. While
--- suppressed the view is only refreshed, so a float the user opened manually
--- (:TendApprove) stays in sync without a hidden one being opened.
--- @private
function Manager:auto_show()
    if self.suppress_auto_show() then
        self.view:refresh()
    else
        self.view:show()
    end
end

--- The last external approvals owner went away: surface what is still pending
--- in the native view (once; nothing pending means nothing to show).
function Manager:external_owner_released()
    if self.model:count() > 0 then
        self:auto_show()
    end
end

--- Rebuild the pending set from approval.list and surface the view. The
--- optional callback receives (err, pending_count) once the sync settles.
--- Automatic syncs defer to an external approvals owner; pass
--- `{ manual = true }` for a user-triggered open that always shows.
--- @param cb? fun(err: string|nil, count: integer|nil)
--- @param opts? { manual?: boolean }
function Manager:sync(cb, opts)
    local manual = opts ~= nil and opts.manual == true
    local client = self.client
    if not client then
        local msg = "tend.approval: not connected"
        self.on_error(msg)
        if cb then
            cb(msg, nil)
        end
        return
    end
    client:request(M.METHOD_LIST, vim.empty_dict(), function(err, result)
        if err then
            local msg = "tend.approval: list failed: " .. err.message
            self.on_error(msg)
            if cb then
                cb(msg, nil)
            end
            return
        end
        local approvals = {}
        local summaries = type(result) == "table" and result.approvals or nil
        if type(summaries) == "table" then
            for _, summary in ipairs(summaries) do
                local approval = normalize(summary)
                if approval then
                    table.insert(approvals, approval)
                end
            end
        end
        self.model:replace(approvals)
        if self.model:count() > 0 then
            if manual then
                self.view:show()
            else
                self:auto_show()
            end
        else
            self.view:refresh()
        end
        if cb then
            cb(nil, self.model:count())
        end
    end)
end

--- Resolve a pending approval via approval.respond. Success marks the approval
--- sent; it leaves only when approval_resolved arrives. On error the failure is
--- reported and pinned on the approval, and the float is shown so it cannot be
--- missed; the daemon decides, we never retry.
--- @param approval_id string
--- @param approved boolean
function Manager:respond(approval_id, approved)
    local client = self.client
    if not client then
        self.on_error("tend.approval: not connected; cannot respond")
        return
    end
    client:request(M.METHOD_RESPOND, {
        approval_id = approval_id,
        approved = approved,
    }, function(err)
        local approval = self.model:get(approval_id)
        if err then
            local msg = "tend.approval: respond failed: " .. err.message
            self.on_error(msg)
            if approval then
                approval.error = msg
                approval.sent = nil
                self.view:show()
            end
            return
        end
        if approval then
            approval.sent = approved
            self.view:refresh()
        end
    end)
end

--- The user dismissed a respond failure: clear it and re-sync, so a stale or
--- already-resolved approval is reconciled away.
--- @param approval_id string
function Manager:dismiss(approval_id)
    local approval = self.model:get(approval_id)
    if approval then
        approval.error = nil
    end
    self:sync()
end

--- @private
--- @param params table prompt.raise params
function Manager:handle_prompt(params)
    if type(params) ~= "table" or params.kind ~= "approval" then
        return
    end
    local approval = normalize(params)
    if approval and self.model:add(approval) then
        self:auto_show()
    end
end

--- Apply a workspace-stream event (approval_requested / approval_resolved).
--- The owner wires this from its workspace-stream subscription; other event
--- types delivered on that stream (task_*, provider_*, memory_*) are ignored.
--- @param event table event envelope with type + payload
function Manager:handle_event(event)
    local payload = type(event.payload) == "table" and event.payload or {}
    if event.type == M.EVENT_RESOLVED then
        if self.model:resolve(payload.approval_id) then
            self.view:refresh()
        end
    elseif event.type == M.EVENT_REQUESTED then
        -- The event carries no decision context; an unknown id means the
        -- prompt.raise predates this connection, so re-list to pick it up.
        if payload.approval_id and not self.model:get(payload.approval_id) then
            self:sync()
        end
    end
end

return M
