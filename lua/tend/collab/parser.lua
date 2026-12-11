--- Markdown section + @tend directive parser for document-first collab mode.
---
--- A pure-Lua port of tend/internal/collab/parse.go (the daemon's parser), so
--- the editor's live section view — ids, 0-indexed half-open body ranges
--- [start_line, end_line), prompt and section hashes — agrees with what the
--- daemon would derive from the same text. The editor is the geometry owner in
--- collab mode (it sends its parsed, extmark-tracked anchors on collab.open /
--- collab.sync_anchors), so exact parity matters for ids and hashes.
---
--- Two directive forms are recognized (whole-line HTML comments):
---
--- ```markdown
--- <!-- @tend id=sec-auth role=security provider=agy mode=direct -->
--- > Direction text (prompt lines)
--- <!-- @tend:content id=sec-auth -->
--- ...section body...
--- <!-- @tend:end id=sec-auth -->
--- ```
---
--- and a single-line directive directly under a heading, which configures that
--- heading's section (`<!-- @tend role=architect Compare approaches -->`).
---
--- Differences from the Go parser, by design: input is the buffer's lines as
--- the editor holds them (no "\r" stripping — the hash must match the
--- AnchorStore's, which hashes the raw buffer lines), and attribute keys /
--- slugs use ASCII classes, treating every non-ASCII byte as a letter.
--- @class tend.collab.Parser
local M = {}

--- One collaborative section. Ranges are 0-indexed; [start_line, end_line)
--- is the body (excluding the heading and directive comment lines), and
--- header_line is the heading or directive-opener line that introduces it.
--- Empty directive fields are nil (Go omitempty).
--- @class tend.collab.Section
--- @field id string
--- @field heading? string
--- @field level? integer
--- @field header_line integer
--- @field start_line integer
--- @field end_line integer
--- @field role? string
--- @field provider? string
--- @field mode? string
--- @field prompt? string
--- @field prompt_hash? string
--- @field section_hash string
--- @field fenced? boolean the section is a fenced @tend directive block

--- A parsed @tend comment: kind is "" (opener), "content", or "end".
--- @class tend.collab.Directive
--- @field kind string
--- @field attrs table<string, string>
--- @field prompt string

--- The fields of a fenced directive block to author.
--- @class tend.collab.DirectiveSpec
--- @field id string
--- @field role? string
--- @field provider? string
--- @field mode? string
--- @field prompt? string

--- The canonical section hash shared with editor.patch_buffer and the
--- AnchorStore: SHA-256 hex of the lines joined by "\n", no trailing newline.
--- @param lines string[]
--- @return string section_hash
function M.section_hash(lines)
    return vim.fn.sha256(table.concat(lines, "\n"))
end

--- Collapse whitespace runs to one space and trim the ends.
--- @param s string
--- @return string normalized
local function normalize_ws(s)
    return vim.trim((s:gsub("%s+", " ")))
end

--- SHA-256 hex of the whitespace-normalized prompt, so reflowing a prompt does
--- not look like a change. A blank prompt has no hash (nil).
--- @param prompt string|nil
--- @return string|nil prompt_hash
function M.prompt_hash(prompt)
    local norm = normalize_ws(prompt or "")
    if norm == "" then
        return nil
    end
    return vim.fn.sha256(norm)
end

--- An empty string as nil (Go omitempty).
--- @param s string|nil
--- @return string|nil value
local function non_empty(s)
    if s == nil or s == "" then
        return nil
    end
    return s
end

--- Read one key=value token from the front of s (values optionally
--- double-quoted). Returns nil when s does not start with a token.
--- @param s string
--- @return string|nil key
--- @return string|nil value
--- @return string|nil rest
local function next_attr(s)
    local eq = s:find("=", 1, true)
    if eq == nil or eq <= 1 then
        return nil, nil, nil
    end
    local key = s:sub(1, eq - 1)
    if not key:match("^[%w_%-\128-\255]+$") then
        return nil, nil, nil
    end
    local v = s:sub(eq + 1)
    if v:sub(1, 1) == '"' then
        local close = v:find('"', 2, true)
        if close == nil then
            return nil, nil, nil
        end
        return key, v:sub(2, close - 1), v:sub(close + 1)
    end
    local value = v:match("^%S*")
    return key, value, v:sub(#value + 1)
end

--- Parse a whole-line @tend comment, or nil when the line is not one. Leading
--- key=value tokens are attributes; the remaining text is the inline prompt
--- (merged after a prompt= attribute).
--- @param line string
--- @return tend.collab.Directive|nil directive
function M.parse_directive(line)
    local body = line:match("^%s*<!%-%-%s*@tend(.-)%s*%-%->%s*$")
    if body == nil then
        return nil
    end
    local kind = ""
    if body:sub(1, 1) == ":" then
        local k, after = body:match("^:(%a+)(.*)$")
        if k ~= "content" and k ~= "end" then
            return nil
        end
        kind, body = k, after
    end
    if body ~= "" and not body:match("^%s") then
        return nil -- "@tendency" and friends
    end
    --- @type table<string, string>
    local attrs = {}
    local rest = body
    while true do
        rest = rest:gsub("^%s+", "")
        local key, value, after = next_attr(rest)
        if key == nil or value == nil or after == nil then
            break
        end
        attrs[key] = value
        rest = after
    end
    local prompt = attrs.prompt or ""
    attrs.prompt = nil
    rest = vim.trim(rest)
    if rest ~= "" then
        prompt = vim.trim(prompt .. " " .. rest)
    end
    --- @type tend.collab.Directive
    local directive = { kind = kind, attrs = attrs, prompt = prompt }
    return directive
end

--- An ATX heading's level and text, or nil. A closing #-run counts only after
--- whitespace (CommonMark), so "# C#" is the heading "C#".
--- @param line string
--- @return integer|nil level
--- @return string|nil text
local function parse_heading(line)
    local hashes, rest = line:match("^(#+)(.*)$")
    if hashes == nil or #hashes > 6 then
        return nil, nil
    end
    if rest ~= "" and not rest:match("^[ \t]") then
        return nil, nil
    end
    -- Strip leading space first so a lone run ("# #") stays the text rather
    -- than reading as a closing sequence.
    local text = rest:gsub("^[ \t]+", ""):gsub("[ \t]+$", "")
    text = text:gsub("[ \t]+#+$", "")
    return #hashes, vim.trim(text)
end

--- The opening code-fence marker of a line (``` or ~~~ runs), or nil.
--- @param line string
--- @return string|nil marker
local function code_fence(line)
    return line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
end

--- Whether `line` closes a code block opened by `fence` (a run of N >= 3
--- backticks or tildes). Per CommonMark and the daemon's parser, the closer
--- has at most 3 leading spaces, at least N of the same fence char, and only
--- trailing spaces or tabs (so "````lua" inside a block does not close it).
--- @param line string
--- @param fence string
--- @return boolean closes
local function closes_fence(line, fence)
    local indent, rest = line:match("^( *)(.*)$")
    if #indent > 3 then
        return false
    end
    local ch = fence:sub(1, 1)
    local run = rest:match("^" .. ch .. "+")
    if run == nil or #run < #fence then
        return false
    end
    local tail = rest:sub(#run + 1)
    return tail:match("^[ \t]*$") ~= nil
end

--- @param line string
--- @return boolean prompt_line a blank or "> " quote line
local function is_prompt_line(line)
    local t = vim.trim(line)
    return t == "" or t:sub(1, 1) == ">"
end

--- Lowercase s and join its alphanumeric runs with "-".
--- @param s string
--- @return string slug
function M.slug(s)
    local parts = {}
    for run in s:lower():gmatch("[%w\128-\255]+") do
        table.insert(parts, run)
    end
    if #parts == 0 then
        return "section"
    end
    return table.concat(parts, "-")
end

--- @class tend.collab.ParserState
--- @field lines string[]
--- @field ids table<string, integer>
--- @field out tend.collab.Section[]
--- @field heading string
--- @field level integer
--- @field open integer|nil index in out of the open heading section

--- @param p tend.collab.ParserState
--- @param id string|nil
--- @param heading string
--- @return string id id (or a slug of heading), suffixed -2, -3... if taken
local function unique_id(p, id, heading)
    local base = non_empty(id) or ("sec-" .. M.slug(heading))
    local n = p.ids[base] or 0
    p.ids[base] = n + 1
    if n == 0 then
        return base
    end
    while true do
        n = n + 1
        local cand = base .. "-" .. n
        if (p.ids[cand] or 0) == 0 then
            p.ids[cand] = 1
            return cand
        end
    end
end

--- @param p tend.collab.ParserState
--- @param s integer 0-indexed start
--- @param e integer 0-indexed exclusive end
--- @return string section_hash
local function hash_range(p, s, e)
    return M.section_hash(vim.list_slice(p.lines, s + 1, e))
end

--- End the open heading section at 0-indexed line `end_line` (exclusive).
--- @param p tend.collab.ParserState
--- @param end_line integer
local function close_heading(p, end_line)
    if p.open == nil then
        return
    end
    local a = p.out[p.open]
    a.end_line = math.max(end_line, a.start_line)
    a.section_hash = hash_range(p, a.start_line, a.end_line)
    p.open = nil
end

--- @param a tend.collab.Section
--- @param d tend.collab.Directive
local function apply_directive(a, d)
    a.role = non_empty(d.attrs.role)
    a.provider = non_empty(d.attrs.provider)
    a.mode = non_empty(d.attrs.mode)
    a.prompt = non_empty(d.prompt)
    a.prompt_hash = M.prompt_hash(d.prompt)
end

--- Whether the opener directive at 1-based line i is followed (after its
--- prompt lines) by an @tend:content marker.
--- @param p tend.collab.ParserState
--- @param i integer 1-based
--- @return boolean opener
local function is_fence_opener(p, i)
    for j = i + 1, #p.lines do
        local d = M.parse_directive(p.lines[j])
        if d then
            return d.kind == "content"
        end
        if not is_prompt_line(p.lines[j]) then
            return false
        end
    end
    return false
end

--- Consume a fenced directive whose opener is 1-based line i; returns the
--- 1-based index of its last line.
--- @param p tend.collab.ParserState
--- @param i integer 1-based
--- @param d tend.collab.Directive
--- @return integer last
local function fenced(p, i, d)
    local prompt = {}
    local j = i + 1
    while j <= #p.lines do
        if M.parse_directive(p.lines[j]) then
            break -- the content marker (is_fence_opener guaranteed it)
        end
        local t = vim.trim(p.lines[j])
        if t ~= "" then
            table.insert(prompt, vim.trim((t:gsub("^>", ""))))
        end
        j = j + 1
    end
    --- @type tend.collab.Section
    local a = {
        id = "",
        heading = non_empty(p.heading),
        level = p.level > 0 and p.level or nil,
        header_line = i - 1,
        start_line = j, -- 0-indexed line after the content marker (1-based j)
        end_line = #p.lines,
        section_hash = "",
        fenced = true,
    }
    apply_directive(a, d)
    if #prompt > 0 then
        a.prompt =
            vim.trim((a.prompt or "") .. "\n" .. table.concat(prompt, "\n"))
        a.prompt_hash = M.prompt_hash(a.prompt)
    end
    a.id = unique_id(p, d.attrs.id, p.heading)
    local last = #p.lines
    local in_code = nil
    for k = j + 1, #p.lines do
        local body_line = p.lines[k]
        if in_code then
            if closes_fence(body_line, in_code) then
                in_code = nil
            end
        else
            in_code = code_fence(body_line)
            if not in_code then
                local e = M.parse_directive(body_line)
                local end_id = e and non_empty(e.attrs.id) or nil
                if
                    e
                    and e.kind == "end"
                    and (
                        end_id == nil
                        or end_id == non_empty(d.attrs.id)
                        or end_id == a.id
                    )
                then
                    a.end_line, last = k - 1, k
                    break
                end
            end
        end
    end
    a.section_hash = hash_range(p, a.start_line, a.end_line)
    table.insert(p.out, a)
    return last
end

--- Extract a Markdown document's collaborative sections in document order.
--- Every ATX heading outside a code fence starts a heading section whose body
--- runs to the next heading or fenced directive; a single-line directive
--- directly under a heading configures it. A fenced directive is its own
--- section (headings inside belong to its body); an unterminated fence runs to
--- the end of the document. Ids come from id= or a slug of the heading.
--- @param lines string[] buffer lines
--- @return tend.collab.Section[] sections
function M.parse(lines)
    --- @type tend.collab.ParserState
    local p = { lines = lines, ids = {}, out = {}, heading = "", level = 0 }
    local in_code = nil
    local i = 1
    while i <= #lines do
        local line = lines[i]
        local level, text = nil, nil
        if in_code then
            if closes_fence(line, in_code) then
                in_code = nil
            end
        else
            in_code = code_fence(line)
            if not in_code then
                level, text = parse_heading(line)
            end
        end
        if level and text then
            close_heading(p, i - 1)
            p.heading, p.level = text, level
            --- @type tend.collab.Section
            local a = {
                id = "",
                heading = non_empty(text),
                level = level,
                header_line = i - 1,
                start_line = i,
                end_line = i,
                section_hash = "",
            }
            local id = nil
            local d = lines[i + 1] and M.parse_directive(lines[i + 1])
            if d and d.kind == "" and not is_fence_opener(p, i + 1) then
                apply_directive(a, d)
                id = d.attrs.id
                a.start_line = i + 1
                i = i + 1
            end
            a.id = unique_id(p, id, text)
            table.insert(p.out, a)
            p.open = #p.out
        elseif not in_code and not code_fence(line) then
            local d = M.parse_directive(line)
            if d and d.kind == "" and is_fence_opener(p, i) then
                close_heading(p, i - 1)
                i = fenced(p, i, d)
            end
        end
        i = i + 1
    end
    close_heading(p, #lines)
    return p.out
end

--- Quote an attribute value when it contains whitespace or a quote-breaking
--- character.
--- @param v string
--- @return string token
local function attr_value(v)
    if v:match('[%s"]') or v == "" then
        return '"' .. v:gsub('"', "'") .. '"'
    end
    return v
end

--- Render a fenced directive block wrapping `body` (possibly empty). The
--- prompt becomes "> " quote lines between the opener and content marker.
--- @param spec tend.collab.DirectiveSpec
--- @param body string[]
--- @return string[] lines
function M.render_directive(spec, body)
    local attrs = { "id=" .. attr_value(spec.id) }
    for _, key in ipairs({ "role", "provider", "mode" }) do
        local v = non_empty(spec[key])
        if v then
            table.insert(attrs, key .. "=" .. attr_value(v))
        end
    end
    local out = { "<!-- @tend " .. table.concat(attrs, " ") .. " -->" }
    for _, l in ipairs(vim.split(spec.prompt or "", "\n", { plain = true })) do
        if vim.trim(l) ~= "" then
            table.insert(out, "> " .. l)
        end
    end
    table.insert(out, "<!-- @tend:content id=" .. attr_value(spec.id) .. " -->")
    vim.list_extend(out, body)
    table.insert(out, "<!-- @tend:end id=" .. attr_value(spec.id) .. " -->")
    return out
end

return M
