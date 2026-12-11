--- External surface ownership, as announced by the daemon.
---
--- Other clients (a terminal panel, a standalone approvals TUI, ...) may
--- register the surfaces they actively own. The daemon broadcasts a
--- `client_surfaces_updated` workspace event whose payload is a full snapshot:
---
---   { surfaces = { [surface] = client_id[] }, clients = { { id, surfaces } } }
---
--- Either shape (or both) may be present; the client.register result may carry
--- the same snapshot under `surfaces` or `active_surfaces`. One tracker lives
--- on each daemon connection (never module-level) and is reset to empty on
--- disconnect, so a vanished daemon always falls back to the native UI.
local M = {}

M.EVENT_SURFACES_UPDATED = "client_surfaces_updated"

--- Surfaces this editor advertises in client.register. "approvals" is
--- deliberately omitted: two editors both claiming it would suppress each
--- other's popups, leaving no client showing approvals at all.
M.NATIVE_SURFACES = { "editor", "chat" }

--- @alias tend.daemon.ExternalSurfacesMode "auto"|"never"

--- Normalize the ui.external_surfaces config value; anything but "never" or
--- "auto" is invalid and falls back to "auto".
--- @param value any
--- @return tend.daemon.ExternalSurfacesMode mode
--- @return boolean valid
function M.resolve_mode(value)
    if value == "never" or value == "auto" then
        return value, true
    end
    return "auto", value == nil
end

--- @class tend.daemon.SurfaceTracker
--- @field private self_id string
--- @field private owners table<string, string[]> surface -> owning client ids
local SurfaceTracker = {}
SurfaceTracker.__index = SurfaceTracker
M.SurfaceTracker = SurfaceTracker

--- @param self_id string This client's own id, excluded from "external".
--- @return tend.daemon.SurfaceTracker
function SurfaceTracker.new(self_id)
    --- @type tend.daemon.SurfaceTracker
    local tracker =
        setmetatable({ self_id = self_id, owners = {} }, SurfaceTracker)
    return tracker
end

--- @param ids any
--- @return string[]
local function string_list(ids)
    local out = {}
    if type(ids) == "table" then
        for _, id in ipairs(ids) do
            if type(id) == "string" and id ~= "" then
                table.insert(out, id)
            end
        end
    end
    return out
end

--- Replace ownership from a wire snapshot. A payload carrying neither
--- `surfaces`/`active_surfaces` nor `clients` is ignored (older daemons).
--- @param payload any
--- @return boolean changed Whether the owner set differs from before.
function SurfaceTracker:apply(payload)
    if type(payload) ~= "table" then
        return false
    end
    local source = payload.surfaces
    if type(source) ~= "table" then
        source = payload.active_surfaces
    end
    local has_map = type(source) == "table"
    local has_clients = type(payload.clients) == "table"
    if not has_map and not has_clients then
        return false
    end
    --- @type table<string, string[]>
    local owners = {}
    local function add(surface, id)
        if type(surface) == "string" then
            owners[surface] = owners[surface] or {}
            if not vim.tbl_contains(owners[surface], id) then
                table.insert(owners[surface], id)
            end
        end
    end
    if has_map then
        for surface, ids in pairs(source) do
            for _, id in ipairs(string_list(ids)) do
                add(surface, id)
            end
        end
    end
    if has_clients then
        for _, client in ipairs(payload.clients) do
            local id = type(client) == "table"
                    and (client.id or client.client_id)
                or nil
            if type(id) == "string" and id ~= "" then
                for _, surface in ipairs(string_list(client.surfaces)) do
                    add(surface, id)
                end
            end
        end
    end
    for _, ids in pairs(owners) do
        table.sort(ids)
    end
    local changed = not vim.deep_equal(owners, self.owners)
    self.owners = owners
    return changed
end

--- Drop all ownership (disconnect/reconnect).
function SurfaceTracker:reset()
    self.owners = {}
end

--- Whether a client other than this one owns the surface.
--- @param surface string
--- @return boolean
function SurfaceTracker:has_external_owner(surface)
    for _, id in ipairs(self.owners[surface] or {}) do
        if id ~= self.self_id then
            return true
        end
    end
    return false
end

return M
